import AgentSwitchMacCore
import AppKit
import QuartzCore
import SwiftUI

// What moves smoothly is moved by Core Animation (docs/ui-v0.md §7.4, 2026-10-04; user, of the classic look's ring
// stepped ten times a turn: 转圈的动画也一卡一卡的): the classic look's ring at work, and a light that breathes (the
// bars a put-away rail leaves on the window's edge). The window server moves the layer at the screen's own rate; the app lays nothing out and draws
// nothing again while it does. They move only while they are told to (seen, and not under Reduce Motion), and every one
// of a kind is at the same point of its motion: time counts from one moment, as Motion's steps do.

extension CAAnimation {
    /// Repeats for ever from where the clock is now in its period, so that every layer it moves keeps the same time.
    func keepingTime() -> Self {
        repeatCount = .infinity
        isRemovedOnCompletion = false
        timeOffset = CACurrentMediaTime().truncatingRemainder(dividingBy: duration)
        return self
    }
}

/// The ring: seven tenths of a circle, round ends, turning clockwise once in `LayerMotion.turn`.
final class TurningRingView: NSView {
    private let ring = CAShapeLayer()
    var color: NSColor = .controlAccentColor { didSet { paint() } }
    var lineWidth: CGFloat = 1.5 { didSet { if lineWidth != oldValue { needsLayout = true } } }
    var turning = false { didSet { if turning != oldValue { move() } } }
    var paletteVersion = 0 { didSet { if paletteVersion != oldValue { paint() } } }

    var hasActiveAnimation: Bool { ring.animation(forKey: Self.key) != nil }
    var activeAnimation: CAAnimation? { ring.animation(forKey: Self.key) }
    var currentStrokeColor: CGColor? { ring.strokeColor }
    var currentContentsScale: CGFloat { ring.contentsScale }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        ring.fillColor = nil
        ring.lineCap = .round
        ring.strokeStart = 0.1
        ring.strokeEnd = 0.8
        // Placed and painted at once: a layer of our own would ease into every change.
        ring.actions = ["position": NSNull(), "bounds": NSNull(), "path": NSNull(), "strokeColor": NSNull(), "lineWidth": NSNull(), "contentsScale": NSNull()]
        layer?.addSublayer(ring)
    }

    required init?(coder: NSCoder) { fatalError("not from a nib") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        updateScale()
        let side = min(bounds.width, bounds.height)
        ring.bounds = CGRect(x: 0, y: 0, width: side, height: side)
        ring.position = CGPoint(x: bounds.midX, y: bounds.midY)
        ring.lineWidth = lineWidth
        ring.path = CGPath(ellipseIn: ring.bounds, transform: nil)
        paint()
        move()
    }

    /// A layer that leaves its window loses what moved it.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateScale()
        move()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateScale()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        paint()
    }

    private func updateScale() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        layer?.contentsScale = scale
        ring.contentsScale = scale
    }

    private func paint() {
        effectiveAppearance.performAsCurrentDrawingAppearance { ring.strokeColor = color.cgColor }
    }

    /// Turning or still, as told; asked again whenever the view is drawn again (an animation may have been dropped).
    func move() {
        guard turning, window != nil else { return ring.removeAllAnimations() }
        guard ring.animation(forKey: Self.key) == nil else { return }
        let turn = CABasicAnimation(keyPath: "transform.rotation.z")
        turn.fromValue = 0
        // The view's own coordinates run upwards: a negative angle is clockwise.
        turn.toValue = -2 * Double.pi
        turn.duration = LayerMotion.turn
        ring.add(turn.keepingTime(), forKey: Self.key)
    }

    private static let key = "turn"
}

/// A light: a bar in one colour, round-ended or square, that breathes — its strength falling and rising again — or is
/// still.
final class BreathingLightView: NSView {
    var color: NSColor = .white { didSet { paint() } }
    var radius: CGFloat = 0 { didSet { layer?.cornerRadius = radius } }
    /// The corners rounded: all of them, or those away from the edge it stands against.
    var corners: CACornerMask = [.layerMinXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMinYCorner, .layerMaxXMaxYCorner] {
        didSet { layer?.maskedCorners = corners }
    }
    var breath: LayerMotion.Breath? { didSet { if breath != oldValue { move(afresh: true) } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("not from a nib") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateScale()
        move()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateScale()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        paint()
    }

    private func updateScale() {
        layer?.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
    }

    private func paint() {
        effectiveAppearance.performAsCurrentDrawingAppearance { layer?.backgroundColor = color.cgColor }
    }

    func move(afresh: Bool = false) {
        guard let layer else { return }
        if afresh { layer.removeAllAnimations() }
        guard let breath, window != nil else { return layer.removeAllAnimations() }
        guard layer.animation(forKey: Self.key) == nil else { return }
        let breathe = CAKeyframeAnimation(keyPath: "opacity")
        breathe.values = breath.strengths
        breathe.duration = breath.period
        if breath.stepped {
            breathe.calculationMode = .discrete
        } else {
            breathe.timingFunctions = breath.strengths.dropFirst().map { _ in CAMediaTimingFunction(name: .easeInEaseOut) }
        }
        layer.add(breathe.keepingTime(), forKey: Self.key)
    }

    private static let key = "breathe"
}

enum LayerMotion {
    /// One turn of the ring, in seconds.
    static let turn: CFTimeInterval = 0.9

    /// How a light breathes: its strengths in turn over `period` seconds, eased from one to the next or, `stepped`,
    /// held and changed at once (the pixel look: steps, no easing).
    struct Breath: Equatable {
        var period: CFTimeInterval
        var strengths: [Double]
        var stepped: Bool

        /// The light of a page at work or waiting for you (`RailBar`), in the look.
        static func of(_ pace: RailBar.Pace, classic: Bool) -> Breath? {
            switch pace {
            case .still: nil
            // Slow enough to be a breath and not a blink (a sleeping Mac's light took five seconds over one).
            case .slow: classic ? Breath(period: 3.2, strengths: [1, 0.3, 1], stepped: false)
                                : Breath(period: 3.2, strengths: [1, 0.65, 0.3, 0.65], stepped: true)
            // What waits for you: twice as quick; in the pixel look the blink's two steps over 1.1 s, as everywhere.
            case .quick: classic ? Breath(period: 1.6, strengths: [1, 0.3, 1], stepped: false)
                                 : Breath(period: Motion.blink * 2, strengths: [1, 0.25], stepped: true)
            }
        }
    }
}

/// The classic look's ring at work, in SwiftUI: `turning` while it is seen and motion is not reduced.
struct TurningRing: NSViewRepresentable {
    var color: NSColor
    var lineWidth: CGFloat = 1.5
    var turning = true
    var paletteVersion: Int = 0

    func makeNSView(context: Context) -> TurningRingView { TurningRingView() }

    func updateNSView(_ view: TurningRingView, context: Context) {
        view.color = color
        view.lineWidth = lineWidth
        view.turning = turning
        view.paletteVersion = paletteVersion
        view.move()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: TurningRingView, context: Context) -> CGSize? { proposal.replacingUnspecifiedDimensions() }
}

/// Waiting dot (`ClassicWaitingDot`): filled center circle + concentric halo ring pulsing purely in Core Animation
/// (WindowServer GPU) with zero SwiftUI main-thread layout/ShapeStyle ticks (`#6270`).
final class PulsingDotView: NSView {
    private let dotLayer = CAShapeLayer()
    private let ringLayer = CAShapeLayer()
    var color: NSColor = .systemOrange { didSet { paint() } }
    var lineWidth: CGFloat = 1.28 { didSet { if lineWidth != oldValue { needsLayout = true } } }
    var pulsing = false { didSet { if pulsing != oldValue { move() } } }
    var paletteVersion = 0 { didSet { if paletteVersion != oldValue { paint() } } }

    var hasActiveAnimation: Bool { ringLayer.animation(forKey: Self.key) != nil }
    var activeAnimation: CAAnimation? { ringLayer.animation(forKey: Self.key) }
    var currentDotColor: CGColor? { dotLayer.fillColor }
    var currentContentsScale: CGFloat { ringLayer.contentsScale }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false
        let noActions: [String: CAAction] = ["position": NSNull(), "bounds": NSNull(), "path": NSNull(), "fillColor": NSNull(), "strokeColor": NSNull(), "lineWidth": NSNull(), "transform": NSNull(), "opacity": NSNull(), "contentsScale": NSNull()]
        dotLayer.actions = noActions
        ringLayer.fillColor = nil
        ringLayer.actions = noActions
        ringLayer.transform = CATransform3DMakeScale(1.3, 1.3, 1)
        ringLayer.opacity = 0.5
        layer?.addSublayer(ringLayer)
        layer?.addSublayer(dotLayer)
    }

    required init?(coder: NSCoder) { fatalError("not from a nib") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        updateScale()
        let side = min(bounds.width, bounds.height)
        guard side > 0 else { return }
        let rect = CGRect(x: 0, y: 0, width: side, height: side)
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let circle = CGPath(ellipseIn: rect, transform: nil)
        dotLayer.bounds = rect
        dotLayer.position = center
        dotLayer.path = circle
        ringLayer.bounds = rect
        ringLayer.position = center
        ringLayer.path = circle
        ringLayer.lineWidth = lineWidth
        paint()
        move()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateScale()
        move()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateScale()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        paint()
    }

    private func updateScale() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        layer?.contentsScale = scale
        dotLayer.contentsScale = scale
        ringLayer.contentsScale = scale
    }

    private func paint() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let cg = color.cgColor
            dotLayer.fillColor = cg
            ringLayer.strokeColor = cg
        }
    }

    func move() {
        guard pulsing, window != nil else {
            ringLayer.removeAllAnimations()
            ringLayer.transform = CATransform3DMakeScale(1.3, 1.3, 1)
            ringLayer.opacity = 0.5
            return
        }
        guard ringLayer.animation(forKey: Self.key) == nil else { return }
        let scale = CAKeyframeAnimation(keyPath: "transform.scale")
        scale.values = [1.3, 1.9, 1.3]
        scale.keyTimes = [0, 0.5, 1]
        scale.timingFunctions = [CAMediaTimingFunction(name: .easeInEaseOut), CAMediaTimingFunction(name: .easeInEaseOut)]

        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0.5, 0.0, 0.5]
        fade.keyTimes = [0, 0.5, 1]
        fade.timingFunctions = [CAMediaTimingFunction(name: .easeInEaseOut), CAMediaTimingFunction(name: .easeInEaseOut)]

        let group = CAAnimationGroup()
        group.animations = [scale, fade]
        group.duration = Motion.blink * 2
        ringLayer.add(group.keepingTime(), forKey: Self.key)
    }

    private static let key = "pulse"
}

struct PulsingDot: NSViewRepresentable {
    var color: NSColor
    var lineWidth: CGFloat = 1.28
    var pulsing = true
    var paletteVersion: Int = 0

    func makeNSView(context: Context) -> PulsingDotView { PulsingDotView() }

    func updateNSView(_ view: PulsingDotView, context: Context) {
        view.color = color
        view.lineWidth = lineWidth
        view.pulsing = pulsing
        view.paletteVersion = paletteVersion
        view.move()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: PulsingDotView, context: Context) -> CGSize? { proposal.replacingUnspecifiedDimensions() }
}

/// Three vertical equalizer bars for Live Island (`IslandBars`), driven purely by GPU `CALayer` scale animations
/// instead of a 20 Hz SwiftUI layout `TimelineView` (`#6270`).
final class IslandBarsView: NSView {
    private let barLayers: [CALayer] = (0..<3).map { _ in CALayer() }
    var color: NSColor = .systemBlue { didSet { paint() } }
    var animating = false { didSet { if animating != oldValue { move() } } }
    var paletteVersion = 0 { didSet { if paletteVersion != oldValue { paint() } } }

    var hasActiveAnimation: Bool { barLayers.contains { $0.animation(forKey: Self.key) != nil } }
    var activeAnimations: [CAAnimation] { barLayers.compactMap { $0.animation(forKey: Self.key) } }
    var currentBarColor: CGColor? { barLayers.first?.backgroundColor }
    var currentContentsScale: CGFloat { barLayers.first?.contentsScale ?? 0 }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        let noActions: [String: CAAction] = ["position": NSNull(), "bounds": NSNull(), "backgroundColor": NSNull(), "cornerRadius": NSNull(), "transform": NSNull(), "contentsScale": NSNull()]
        for (i, bar) in barLayers.enumerated() {
            bar.actions = noActions
            let h = 0.35 + 0.65 * abs(sin(0.3 * 3.1 + Double(i) * 1.3))
            bar.transform = CATransform3DMakeScale(1, CGFloat(h), 1)
            layer?.addSublayer(bar)
        }
    }

    required init?(coder: NSCoder) { fatalError("not from a nib") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        updateScale()
        let barW: CGFloat = 2.6
        let spacing: CGFloat = 2
        let fullH = min(11, bounds.height)
        let totalW = barW * 3 + spacing * 2
        let startX = (bounds.width - totalW) / 2 + barW / 2
        let midY = bounds.midY
        for (i, bar) in barLayers.enumerated() {
            bar.bounds = CGRect(x: 0, y: 0, width: barW, height: fullH)
            bar.position = CGPoint(x: startX + CGFloat(i) * (barW + spacing), y: midY)
            bar.cornerRadius = barW / 2
        }
        paint()
        move()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateScale()
        move()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateScale()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        paint()
    }

    private func updateScale() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        layer?.contentsScale = scale
        for bar in barLayers { bar.contentsScale = scale }
    }

    private func paint() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let cg = color.cgColor
            for bar in barLayers { bar.backgroundColor = cg }
        }
    }

    func move() {
        guard animating, window != nil else {
            for (i, bar) in barLayers.enumerated() {
                bar.removeAllAnimations()
                let h = 0.35 + 0.65 * abs(sin(0.3 * 3.1 + Double(i) * 1.3))
                bar.transform = CATransform3DMakeScale(1, CGFloat(h), 1)
            }
            return
        }
        let duration: CFTimeInterval = 1.05
        let now = CACurrentMediaTime()
        for (i, bar) in barLayers.enumerated() {
            guard bar.animation(forKey: Self.key) == nil else { continue }
            let anim = CAKeyframeAnimation(keyPath: "transform.scale.y")
            anim.values = [0.35, 1.0, 0.35]
            anim.keyTimes = [0, 0.5, 1]
            anim.timingFunctions = [CAMediaTimingFunction(name: .easeInEaseOut), CAMediaTimingFunction(name: .easeInEaseOut)]
            anim.duration = duration
            anim.repeatCount = .infinity
            anim.isRemovedOnCompletion = false
            anim.timeOffset = (now + Double(i) * 0.28).truncatingRemainder(dividingBy: duration)
            bar.add(anim, forKey: Self.key)
        }
    }

    private static let key = "bars"
}

struct GPUIslandBars: NSViewRepresentable {
    var color: NSColor
    var animating = true
    var paletteVersion: Int = 0

    func makeNSView(context: Context) -> IslandBarsView { IslandBarsView() }

    func updateNSView(_ view: IslandBarsView, context: Context) {
        view.color = color
        view.animating = animating
        view.paletteVersion = paletteVersion
        view.move()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: IslandBarsView, context: Context) -> CGSize? { proposal.replacingUnspecifiedDimensions() }
}

/// Sliding indeterminate linear progress bar driven purely by Core Animation (`position.x`), replacing SwiftUI `.repeatForever` (`#6270`).
final class IndeterminateBarView: NSView {
    private let trackLayer = CALayer()
    private let runnerLayer = CALayer()
    var trackColor: NSColor = .separatorColor { didSet { paint() } }
    var runnerColor: NSColor = .controlAccentColor { didSet { paint() } }
    var cornerRadius: CGFloat = 2.5 { didSet { if cornerRadius != oldValue { needsLayout = true } } }
    var animate = false { didSet { if animate != oldValue { move(reset: true) } } }
    var paletteVersion = 0 { didSet { if paletteVersion != oldValue { paint() } } }
    private var lastWidth: CGFloat = -1

    var hasActiveAnimation: Bool { runnerLayer.animation(forKey: Self.key) != nil }
    var activeAnimation: CAAnimation? { runnerLayer.animation(forKey: Self.key) }
    var currentRunnerColor: CGColor? { runnerLayer.backgroundColor }
    var currentContentsScale: CGFloat { runnerLayer.contentsScale }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        let noActions: [String: CAAction] = ["position": NSNull(), "bounds": NSNull(), "backgroundColor": NSNull(), "cornerRadius": NSNull(), "contentsScale": NSNull()]
        trackLayer.actions = noActions
        trackLayer.masksToBounds = true
        runnerLayer.actions = noActions
        layer?.addSublayer(trackLayer)
        trackLayer.addSublayer(runnerLayer)
    }

    required init?(coder: NSCoder) { fatalError("not from a nib") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        updateScale()
        let width = bounds.width
        let height = bounds.height
        guard width > 0, height > 0 else { return }
        let runnerW = min(width, max(32, min(110, width * 0.28)))
        trackLayer.frame = bounds
        trackLayer.cornerRadius = cornerRadius
        runnerLayer.bounds = CGRect(x: 0, y: 0, width: runnerW, height: height)
        runnerLayer.cornerRadius = cornerRadius
        paint()
        let widthChanged = abs(width - lastWidth) > 0.5
        lastWidth = width
        move(reset: widthChanged)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateScale()
        move(reset: window == nil)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateScale()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        paint()
    }

    private func updateScale() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        layer?.contentsScale = scale
        trackLayer.contentsScale = scale
        runnerLayer.contentsScale = scale
    }

    private func paint() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            trackLayer.backgroundColor = trackColor.cgColor
            runnerLayer.backgroundColor = runnerColor.cgColor
        }
    }

    func move(reset: Bool = false) {
        if reset { runnerLayer.removeAllAnimations() }
        let width = bounds.width
        let height = bounds.height
        guard width > 0, height > 0 else {
            runnerLayer.removeAllAnimations()
            return
        }
        let runnerW = runnerLayer.bounds.width
        let travel = max(0, width - runnerW)
        let midY = height / 2
        guard animate, window != nil, travel > 0 else {
            runnerLayer.removeAllAnimations()
            runnerLayer.position = CGPoint(x: travel * 0.35 + runnerW / 2, y: midY)
            return
        }
        guard runnerLayer.animation(forKey: Self.key) == nil else { return }
        runnerLayer.position = CGPoint(x: runnerW / 2, y: midY)
        let slide = CABasicAnimation(keyPath: "position.x")
        slide.fromValue = runnerW / 2
        slide.toValue = width - runnerW / 2
        slide.duration = 1.05
        slide.autoreverses = true
        slide.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        slide.repeatCount = .infinity
        slide.isRemovedOnCompletion = false
        runnerLayer.add(slide, forKey: Self.key)
    }

    private static let key = "slide"
}

struct GPUIndeterminateBar: NSViewRepresentable {
    var trackColor: NSColor
    var runnerColor: NSColor
    var cornerRadius: CGFloat
    var animate: Bool
    var paletteVersion: Int = 0

    func makeNSView(context: Context) -> IndeterminateBarView { IndeterminateBarView() }

    func updateNSView(_ view: IndeterminateBarView, context: Context) {
        view.trackColor = trackColor
        view.runnerColor = runnerColor
        view.cornerRadius = cornerRadius
        view.animate = animate
        view.paletteVersion = paletteVersion
        view.move()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: IndeterminateBarView, context: Context) -> CGSize? { proposal.replacingUnspecifiedDimensions() }
}

/// A light in SwiftUI: breathing as `breath` says, still without one.
struct BreathingLight: NSViewRepresentable {
    var color: NSColor
    var radius: CGFloat = 0
    var corners: CACornerMask = [.layerMinXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMinYCorner, .layerMaxXMaxYCorner]
    var breath: LayerMotion.Breath?

    func makeNSView(context: Context) -> BreathingLightView { BreathingLightView() }

    func updateNSView(_ view: BreathingLightView, context: Context) {
        view.color = color
        view.radius = radius
        view.corners = corners
        view.breath = breath
        view.move()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: BreathingLightView, context: Context) -> CGSize? { proposal.replacingUnspecifiedDimensions() }
}

/// Pixel-mode braille spinner (`BrailleSpinner`): pre-renders the 10 monospaced braille glyphs into shared `CGImage`
/// frames and steps them purely in Core Animation (`CAKeyframeAnimation` on `contents`, `calculationMode = .discrete`),
/// eliminating the 90 ms SwiftUI `TimelineView` main-thread ticks (`#6405`).
final class BrailleLayerView: NSView {
    private struct CacheKey: Hashable {
        let sizeTenths: Int
        let scaleTenths: Int
        let r: UInt8
        let g: UInt8
        let b: UInt8
        let a: UInt8
    }

    private static var frameCache: [CacheKey: [CGImage]] = [:]
    private static let maxCacheEntries = 32

    private let glyphLayer = CALayer()
    private var frames: [CGImage] = []
    private var renderedKey: CacheKey?

    var glyphSize: CGFloat = 12 { didSet { if abs(glyphSize - oldValue) > 0.01 { rebuildFrames(); needsLayout = true } } }
    var color: NSColor = .controlAccentColor { didSet { rebuildFrames() } }
    var animating = false { didSet { if animating != oldValue { move() } } }
    var paletteVersion = 0 { didSet { if paletteVersion != oldValue { rebuildFrames() } } }

    var hasActiveAnimation: Bool { glyphLayer.animation(forKey: Self.key) != nil }
    var activeAnimation: CAKeyframeAnimation? { glyphLayer.animation(forKey: Self.key) as? CAKeyframeAnimation }
    var currentContentsScale: CGFloat { glyphLayer.contentsScale }
    var currentFrameCount: Int { frames.count }
    var currentStaticFrame: CGImage? { frames.first }
    var currentRenderedRGBA: (UInt8, UInt8, UInt8, UInt8)? { renderedKey.map { ($0.r, $0.g, $0.b, $0.a) } }

    static func frameSize(for glyphSize: CGFloat) -> CGSize {
        let width = max(4, (glyphSize * 2 / 3).rounded())
        let font = NSFont.monospacedSystemFont(ofSize: glyphSize, weight: .regular)
        let height = ceil(max(glyphSize, font.ascender - font.descender + font.leading))
        return CGSize(width: width, height: height)
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        glyphLayer.contentsGravity = .center
        glyphLayer.actions = ["position": NSNull(), "bounds": NSNull(), "contents": NSNull(), "contentsScale": NSNull()]
        layer?.addSublayer(glyphLayer)
    }

    required init?(coder: NSCoder) { fatalError("not from a nib") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        let box = Self.frameSize(for: glyphSize)
        glyphLayer.bounds = CGRect(origin: .zero, size: box)
        glyphLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        rebuildFrames()
        move()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { rebuildFrames() }
        move()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        rebuildFrames()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        rebuildFrames()
    }

    private func currentScale() -> CGFloat {
        max(1, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2)
    }

    private func resolvedSRGB() -> (color: NSColor, r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        var resolved: NSColor = .labelColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            resolved = color.usingColorSpace(.sRGB)
                ?? NSColor(cgColor: color.cgColor)?.usingColorSpace(.sRGB)
                ?? NSColor.labelColor.usingColorSpace(.sRGB)
                ?? color
        }
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
        resolved.getRed(&r, green: &g, blue: &b, alpha: &a)
        func byte(_ v: CGFloat) -> UInt8 { UInt8(max(0, min(255, Int((v * 255).rounded())))) }
        return (resolved, byte(r), byte(g), byte(b), byte(a))
    }

    private static func rasterizeFrames(glyphSize: CGFloat, scale: CGFloat, color: NSColor) -> [CGImage] {
        let box = frameSize(for: glyphSize)
        let pxW = max(1, Int((box.width * scale).rounded()))
        let pxH = max(1, Int((box.height * scale).rounded()))
        let font = NSFont.monospacedSystemFont(ofSize: glyphSize, weight: .regular)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue

        return BrailleSpinner.frames.compactMap { glyph in
            guard let ctx = CGContext(data: nil, width: pxW, height: pxH, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: colorSpace, bitmapInfo: bitmapInfo) else { return nil }
            ctx.scaleBy(x: scale, y: scale)
            let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = nsCtx
            let attr = NSAttributedString(string: glyph, attributes: attrs)
            let textSize = attr.size()
            let origin = NSPoint(x: (box.width - textSize.width) / 2, y: (box.height - textSize.height) / 2)
            attr.draw(at: origin)
            NSGraphicsContext.restoreGraphicsState()
            return ctx.makeImage()
        }
    }

    private func rebuildFrames() {
        let scale = currentScale()
        layer?.contentsScale = scale
        glyphLayer.contentsScale = scale

        let resolved = resolvedSRGB()
        let key = CacheKey(
            sizeTenths: Int((glyphSize * 10).rounded()),
            scaleTenths: Int((scale * 10).rounded()),
            r: resolved.r, g: resolved.g, b: resolved.b, a: resolved.a
        )
        if key == renderedKey, !frames.isEmpty { return }

        let nextFrames: [CGImage]
        if let cached = Self.frameCache[key] {
            nextFrames = cached
        } else {
            let built = Self.rasterizeFrames(glyphSize: glyphSize, scale: scale, color: resolved.color)
            if Self.frameCache.count >= Self.maxCacheEntries { Self.frameCache.removeAll(keepingCapacity: true) }
            Self.frameCache[key] = built
            nextFrames = built
        }

        renderedKey = key
        frames = nextFrames
        glyphLayer.contents = nextFrames.first
        if animating, window != nil, !nextFrames.isEmpty {
            attachAnimation()
        }
    }

    func move() {
        guard animating, window != nil, !frames.isEmpty else {
            glyphLayer.removeAllAnimations()
            glyphLayer.contents = frames.first
            return
        }
        guard glyphLayer.animation(forKey: Self.key) == nil else { return }
        attachAnimation()
    }

    private func attachAnimation() {
        let anim = CAKeyframeAnimation(keyPath: "contents")
        anim.values = frames
        anim.calculationMode = .discrete
        anim.duration = Motion.spinner * Double(frames.count)
        glyphLayer.add(anim.keepingTime(), forKey: Self.key)
    }

    private static let key = "braille"
}

struct GPUBrailleSpinner: NSViewRepresentable {
    var size: CGFloat
    var color: NSColor
    var animating = true
    var paletteVersion: Int = 0

    func makeNSView(context: Context) -> BrailleLayerView { BrailleLayerView() }

    func updateNSView(_ view: BrailleLayerView, context: Context) {
        view.glyphSize = size
        view.color = color
        view.animating = animating
        view.paletteVersion = paletteVersion
        view.move()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: BrailleLayerView, context: Context) -> CGSize? {
        BrailleLayerView.frameSize(for: size)
    }
}
