import AgentSwitchMacCore
import AppKit
import QuartzCore
import SwiftUI

// Real frontend Christmas visual decorations (Classic + Pixel, Light + Dark):
// - Winter sky wash + crisp snowflakes (Core Animation CAEmitterLayer + sRGB sprite cache + static fallback)
// - Delicate fairy lights strip under MainBar (static wire + Core Animation GPU alternating bulb opacity)
// - Organic snowdrift caps on Classic cards & compose boxes
// - Compact top bar holiday pill
// - Santa hats for every RoomFaceView member (Classic vector + Pixel 12×8 sprite)
//
// All decorative layers are strictly non-interactive (`allowsHitTesting(false)` / `hitTest(_) -> nil`),
// run entirely on the GPU without SwiftUI display-graph ticks, never touch raw terminal panes, and freeze
// cleanly under Reduce Motion, Low Power Mode, hidden/occluded/minimized windows, or `-designPreview`.

/// Soft winter sky gradient wash along top window chrome and non-terminal page headers.
struct ChristmasWinterSky: View {
    var height: CGFloat = 78
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let dark = scheme == .dark
        LinearGradient(
            stops: [
                .init(color: (dark ? ChristmasPalette.skyTopDark : ChristmasPalette.skyTopLight).opacity(dark ? 0.62 : 0.60), location: 0),
                .init(color: (dark ? ChristmasPalette.skyMidDark : ChristmasPalette.skyMidLight).opacity(dark ? 0.24 : 0.26), location: 0.56),
                .init(color: Color.clear, location: 1),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
        .frame(height: height)
        .frame(maxWidth: .infinity)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - Core Animation motion monitor & sRGB bitmap helpers

/// Observes window occlusion/miniaturization, Low Power Mode, and Reduce Motion for Christmas AppKit layers,
/// feeding `ChristmasMotionPolicy.shouldAnimate(...)` and cleaning up every observer on detach and `deinit`.
@MainActor
private final class ChristmasMotionMonitor {
    private weak var view: NSView?
    private var onScreen: Bool = true
    private var reduceMotion: Bool = false
    private var closing: Bool = false
    private var current: Bool?
    private let onChange: (Bool) -> Void

    private nonisolated(unsafe) var defaultObservers: [NSObjectProtocol] = []
    private nonisolated(unsafe) var workspaceObservers: [NSObjectProtocol] = []
    private nonisolated(unsafe) var windowObservers: [NSObjectProtocol] = []

    init(view: NSView, onChange: @escaping (Bool) -> Void) {
        self.view = view
        self.onChange = onChange

        let center = NotificationCenter.default
        defaultObservers = [
            center.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            },
        ]
        workspaceObservers = [
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            },
        ]
    }

    deinit {
        let center = NotificationCenter.default
        for observer in defaultObservers { center.removeObserver(observer) }
        for observer in windowObservers { center.removeObserver(observer) }
        let wsCenter = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers { wsCenter.removeObserver(observer) }
    }

    func update(onScreen: Bool, reduceMotion: Bool) {
        self.onScreen = onScreen
        self.reduceMotion = reduceMotion
        refresh()
    }

    func detachWindow(resetState: Bool = false) {
        let center = NotificationCenter.default
        for observer in windowObservers { center.removeObserver(observer) }
        windowObservers = []
        if resetState {
            closing = false
            current = nil
        }
    }

    func attachWindow(_ window: NSWindow?) {
        detachWindow()
        closing = false
        guard let window else {
            refresh(forceWindowDetached: true)
            return
        }
        let center = NotificationCenter.default
        let names: [NSNotification.Name] = [
            NSWindow.didChangeOcclusionStateNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification,
        ]
        windowObservers = names.map { name in
            center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.closing = false
                    self?.refresh()
                }
            }
        }
        windowObservers.append(
            center.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.closing = true
                    self?.refresh()
                }
            }
        )
        refresh()
    }

    func refresh(forceWindowDetached: Bool = false) {
        let next = evaluate(forceWindowDetached: forceWindowDetached)
        guard next != current else { return }
        current = next
        onChange(next)
    }

    private func evaluate(forceWindowDetached: Bool) -> Bool {
        let window = (forceWindowDetached || closing) ? nil : view?.window
        let windowVisible = (window?.isVisible ?? false)
            && (window?.occlusionState.contains(.visible) ?? false)
            && !(view?.isHiddenOrHasHiddenAncestor ?? true)
        let windowMiniaturized = window?.isMiniaturized ?? false
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        let reduced = reduceMotion || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        return ChristmasMotionPolicy.shouldAnimate(
            previewOnly: AppDelegate.previewOnly,
            reduceMotion: reduced,
            lowPowerMode: lowPower,
            onScreen: onScreen,
            windowVisible: windowVisible,
            windowMiniaturized: windowMiniaturized
        )
    }
}

/// Creates a top-down sRGB bitmap `CGContext` at `scale` backing scale so decorative sprites and static
/// fallbacks never hit XDR HDR `ColorBox.resolveHDR` / ColorSync lookups.
private func makeSRGBContext(logicalSize: CGSize, scale: CGFloat, antialias: Bool) -> CGContext? {
    let pxW = Int((logicalSize.width * scale).rounded(.up))
    let pxH = Int((logicalSize.height * scale).rounded(.up))
    guard pxW > 0, pxH > 0 else { return nil }
    guard let ctx = CGContext(
        data: nil,
        width: pxW,
        height: pxH,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: ChristmasPalette.sRGB,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }
    ctx.setAllowsAntialiasing(antialias)
    ctx.setShouldAntialias(antialias)
    ctx.translateBy(x: 0, y: CGFloat(pxH))
    ctx.scaleBy(x: scale, y: -scale)
    return ctx
}

private func quantizedScaleHalf(_ scale: CGFloat) -> Int {
    max(2, Int((scale * 2).rounded()))
}

// MARK: - Snowflakes (CAEmitterLayer + sRGB sprite cache + static fallback)

/// Pre-rendered sRGB snowflake sprite set cached once per `(classic, dark, scale)`.
@MainActor
private final class ChristmasSnowSpriteCache {
    struct Key: Hashable {
        let classic: Bool
        let dark: Bool
        let scaleHalf: Int
    }

    struct Sprites {
        let crystalPrimary: CGImage
        let crystalAlt: CGImage
        let dotPrimary: CGImage
        let dotFrosted: CGImage
    }

    static let shared = ChristmasSnowSpriteCache()
    private var cache: [Key: Sprites] = [:]

    func sprites(classic: Bool, dark: Bool, scale: CGFloat) -> Sprites? {
        let key = Key(classic: classic, dark: dark, scaleHalf: quantizedScaleHalf(scale))
        if let hit = cache[key] { return hit }
        let renderScale = CGFloat(key.scaleHalf) / 2.0
        guard let built = build(classic: classic, dark: dark, scale: renderScale) else { return nil }
        if cache.count >= 16 { cache.removeAll(keepingCapacity: true) }
        cache[key] = built
        return built
    }

    private func build(classic: Bool, dark: Bool, scale: CGFloat) -> Sprites? {
        if classic {
            guard
                let c1 = renderClassicCrystal(radius: 5.4, dark: dark, mint: false, scale: scale),
                let c2 = renderClassicCrystal(radius: 4.1, dark: dark, mint: true, scale: scale),
                let d1 = renderClassicDot(radius: 2.1, dark: dark, frosted: false, scale: scale),
                let d2 = renderClassicDot(radius: 2.0, dark: dark, frosted: true, scale: scale)
            else { return nil }
            return Sprites(crystalPrimary: c1, crystalAlt: c2, dotPrimary: d1, dotFrosted: d2)
        } else {
            guard
                let c1 = renderPixelCrystal(px: 2.0, dark: dark, mint: false, scale: scale),
                let c2 = renderPixelCrystal(px: 1.5, dark: dark, mint: true, scale: scale),
                let d1 = renderPixelDot(px: 2.0, dark: dark, frosted: false, scale: scale),
                let d2 = renderPixelDot(px: 3.0, dark: dark, frosted: true, scale: scale)
            else { return nil }
            return Sprites(crystalPrimary: c1, crystalAlt: c2, dotPrimary: d1, dotFrosted: d2)
        }
    }

    private func renderClassicCrystal(radius r: CGFloat, dark: Bool, mint: Bool, scale: CGFloat) -> CGImage? {
        let side = ceil((r + 3.0) * 2.0)
        guard let ctx = makeSRGBContext(logicalSize: CGSize(width: side, height: side), scale: scale, antialias: true) else { return nil }
        let center = CGPoint(x: side * 0.5, y: side * 0.5)
        let lineW = max(0.85, r * 0.19)
        ctx.setLineCap(.round)
        if dark {
            let hex = mint ? ChristmasPalette.snowMintDarkHex : ChristmasPalette.snowWhiteHex
            ctx.setStrokeColor(ChristmasPalette.cg(hex, alpha: 0.34))
            ctx.setLineWidth(lineW)
            Self.addSnowflakePath(to: ctx, center: center, radius: r, rotation: 0)
            ctx.strokePath()
        } else {
            ctx.setStrokeColor(ChristmasPalette.cg(ChristmasPalette.snowOutlineLightHex, alpha: 0.68))
            ctx.setLineWidth(lineW + 1.4)
            Self.addSnowflakePath(to: ctx, center: CGPoint(x: center.x, y: center.y + 0.6), radius: r, rotation: 0)
            ctx.strokePath()

            ctx.setStrokeColor(ChristmasPalette.cg(ChristmasPalette.snowWhiteHex, alpha: 0.96))
            ctx.setLineWidth(lineW)
            Self.addSnowflakePath(to: ctx, center: center, radius: r, rotation: 0)
            ctx.strokePath()
        }
        return ctx.makeImage()
    }

    private func renderClassicDot(radius r: CGFloat, dark: Bool, frosted: Bool, scale: CGFloat) -> CGImage? {
        let side = ceil((r + 2.0) * 2.0)
        guard let ctx = makeSRGBContext(logicalSize: CGSize(width: side, height: side), scale: scale, antialias: true) else { return nil }
        let c = side * 0.5
        let rect = CGRect(x: c - r, y: c - r, width: r * 2, height: r * 2)
        if dark {
            let hex = frosted ? ChristmasPalette.snowMintDarkHex : ChristmasPalette.snowWhiteHex
            ctx.setFillColor(ChristmasPalette.cg(hex, alpha: 0.28))
            ctx.fillEllipse(in: rect)
        } else if frosted {
            ctx.setFillColor(ChristmasPalette.cg(ChristmasPalette.snowFrostLightHex, alpha: 0.46))
            ctx.fillEllipse(in: rect)
        } else {
            let halo = rect.insetBy(dx: -0.7, dy: -0.7)
            ctx.setFillColor(ChristmasPalette.cg(ChristmasPalette.snowOutlineLightHex, alpha: 0.45))
            ctx.fillEllipse(in: halo)
            ctx.setFillColor(ChristmasPalette.cg(ChristmasPalette.snowWhiteHex, alpha: 0.92))
            ctx.fillEllipse(in: rect)
        }
        return ctx.makeImage()
    }

    private func renderPixelCrystal(px: CGFloat, dark: Bool, mint: Bool, scale: CGFloat) -> CGImage? {
        let side = ceil(5 * px + 2)
        guard let ctx = makeSRGBContext(logicalSize: CGSize(width: side, height: side), scale: scale, antialias: false) else { return nil }
        let ox = ((side - 5 * px) * 0.5).rounded(.down)
        let oy = ((side - 5 * px) * 0.5).rounded(.down)
        if dark {
            let hex = mint ? ChristmasPalette.snowMintDarkHex : ChristmasPalette.snowWhiteHex
            ctx.setFillColor(ChristmasPalette.cg(hex, alpha: 0.34))
            for (gx, gy) in Self.pixelCrystalCoords {
                ctx.fill(CGRect(x: ox + CGFloat(gx) * px, y: oy + CGFloat(gy) * px, width: px, height: px))
            }
        } else {
            ctx.setFillColor(ChristmasPalette.cg(ChristmasPalette.snowOutlineLightHex, alpha: 0.65))
            for (gx, gy) in Self.pixelCrystalCoords {
                ctx.fill(CGRect(x: ox + CGFloat(gx) * px + 1, y: oy + CGFloat(gy) * px + 1, width: px, height: px))
            }
            ctx.setFillColor(ChristmasPalette.cg(ChristmasPalette.snowWhiteHex, alpha: 0.96))
            for (gx, gy) in Self.pixelCrystalCoords {
                ctx.fill(CGRect(x: ox + CGFloat(gx) * px, y: oy + CGFloat(gy) * px, width: px, height: px))
            }
        }
        return ctx.makeImage()
    }

    private func renderPixelDot(px: CGFloat, dark: Bool, frosted: Bool, scale: CGFloat) -> CGImage? {
        let side = ceil(px + 2)
        guard let ctx = makeSRGBContext(logicalSize: CGSize(width: side, height: side), scale: scale, antialias: false) else { return nil }
        let r = CGRect(x: 0, y: 0, width: px, height: px)
        if dark {
            let hex = frosted ? ChristmasPalette.snowMintDarkHex : ChristmasPalette.snowWhiteHex
            ctx.setFillColor(ChristmasPalette.cg(hex, alpha: 0.28))
            ctx.fill(r)
        } else if frosted {
            ctx.setFillColor(ChristmasPalette.cg(ChristmasPalette.snowFrostLightHex, alpha: 0.50))
            ctx.fill(r)
        } else {
            ctx.setFillColor(ChristmasPalette.cg(ChristmasPalette.snowOutlineLightHex, alpha: 0.50))
            ctx.fill(r.offsetBy(dx: 1, dy: 1))
            ctx.setFillColor(ChristmasPalette.cg(ChristmasPalette.snowWhiteHex, alpha: 0.94))
            ctx.fill(r)
        }
        return ctx.makeImage()
    }

    static let pixelCrystalCoords: [(Int, Int)] = [
        (2, 0),
        (1, 1), (2, 1), (3, 1),
        (0, 2), (1, 2), (2, 2), (3, 2), (4, 2),
        (1, 3), (2, 3), (3, 3),
        (2, 4),
    ]

    static func addSnowflakePath(to ctx: CGContext, center: CGPoint, radius: CGFloat, rotation: Double) {
        for arm in 0..<6 {
            let a = rotation + Double(arm) * Double.pi / 3.0
            let dx = cos(a), dy = sin(a)
            ctx.move(to: center)
            ctx.addLine(to: CGPoint(x: center.x + dx * radius, y: center.y + dy * radius))
            if radius >= 4.2 {
                let mid = CGPoint(x: center.x + dx * radius * 0.58, y: center.y + dy * radius * 0.58)
                let barb = radius * 0.30
                for sign in [-1.0, 1.0] {
                    let ba = a + sign * Double.pi / 4.2
                    ctx.move(to: mid)
                    ctx.addLine(to: CGPoint(x: mid.x + cos(ba) * barb, y: mid.y + sin(ba) * barb))
                }
            }
        }
    }
}

/// Crisp snowflakes layer (6-pointed vector flakes + snow dots in Classic; 5×5 & 2×2 pixel sprites in Pixel).
/// Driven purely by Core Animation (`CAEmitterLayer` + sRGB pre-rendered sprites) with a zero-CPU static
/// fallback `CALayer` under `-designPreview`, Reduce Motion, Low Power Mode, or off-screen/minimized windows.
struct ChristmasSnowflakesLayer: View {
    var height: CGFloat = 78
    var density: Int = 34
    @Environment(\.interfaceLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.onScreen) private var onScreen

    var body: some View {
        ChristmasSnowflakesRepresentable(
            height: height,
            density: density,
            classic: look.isClassic,
            dark: scheme == .dark,
            reduceMotion: reduceMotion,
            onScreen: onScreen
        )
        .frame(height: height)
        .frame(maxWidth: .infinity)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct ChristmasSnowflakesRepresentable: NSViewRepresentable {
    let height: CGFloat
    let density: Int
    let classic: Bool
    let dark: Bool
    let reduceMotion: Bool
    let onScreen: Bool

    func makeNSView(context: Context) -> ChristmasSnowflakesNSView {
        ChristmasSnowflakesNSView()
    }

    func updateNSView(_ view: ChristmasSnowflakesNSView, context: Context) {
        view.configure(
            density: density,
            classic: classic,
            dark: dark,
            reduceMotion: reduceMotion,
            onScreen: onScreen
        )
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ChristmasSnowflakesNSView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 0, height: height)
    }
}

@MainActor
private final class ChristmasSnowflakesNSView: NSView {
    private struct Config: Equatable {
        let density: Int
        let classic: Bool
        let dark: Bool
    }

    private struct StaticKey: Equatable {
        let widthPx: Int
        let heightPx: Int
        let scaleHalf: Int
        let config: Config
    }

    private struct Flake {
        let xJitter: Double
        let y: Double
        let size: Double
        let phase: Double
        let isCrystal: Bool
        let isFrosted: Bool
        let opacity: Double
    }

    private static let staticFlakes: [Flake] = {
        var state: UInt64 = 0x2026_1225_A6E7_5393
        func next() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Double((state >> 33) & 0x7FFF_FFFF) / Double(0x7FFF_FFFF)
        }
        return (0..<48).map { i in
            let isCrystal = i % 3 == 0
            let xJitter = next()
            let y = 0.08 + next() * 0.78
            let size = isCrystal ? (3.6 + next() * 3.2) : (1.5 + next() * 1.4)
            _ = next() // preserve deterministic sequence (speed)
            _ = next() // preserve deterministic sequence (sway)
            let phase = next() * Double.pi * 2
            let isFrosted = !isCrystal && (i % 2 == 1)
            let opacity = isCrystal ? (0.24 + next() * 0.14) : (0.16 + next() * 0.14)
            return Flake(xJitter: xJitter, y: y, size: size, phase: phase,
                         isCrystal: isCrystal, isFrosted: isFrosted, opacity: opacity)
        }
    }()

    private let emitterLayer = CAEmitterLayer()
    private let emitterMask = CAGradientLayer()
    private let staticLayer = CALayer()
    private var monitor: ChristmasMotionMonitor!

    private var config = Config(density: 34, classic: true, dark: false)
    private var animating = false
    private var lastBoundsSize: CGSize = .zero
    private var lastScaleHalf: Int = 0
    private var cellsKey: (Config, Int, Int)?
    private var staticKey: StaticKey?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        clipsToBounds = true
        layer?.masksToBounds = true

        // Soft vertical fade mask on GPU so falling particles never clip abruptly at the band edges.
        // Standard macOS non-flipped unit coords: y=1 is top, y=0 is bottom.
        emitterMask.startPoint = CGPoint(x: 0.5, y: 1.0)
        emitterMask.endPoint = CGPoint(x: 0.5, y: 0.0)
        emitterMask.colors = [
            ChristmasPalette.cg(ChristmasPalette.snowWhiteHex, alpha: 0.35),
            ChristmasPalette.cg(ChristmasPalette.snowWhiteHex, alpha: 1.0),
            ChristmasPalette.cg(ChristmasPalette.snowWhiteHex, alpha: 1.0),
            ChristmasPalette.cg(ChristmasPalette.snowWhiteHex, alpha: 0.0),
        ]
        emitterMask.locations = [0.0, 0.10, 0.76, 1.0]

        emitterLayer.emitterShape = .rectangle
        emitterLayer.emitterMode = .volume
        emitterLayer.renderMode = .unordered
        emitterLayer.mask = emitterMask
        emitterLayer.birthRate = 0
        emitterLayer.speed = 0
        emitterLayer.isHidden = true

        staticLayer.contentsGravity = .resize
        staticLayer.isHidden = false

        layer?.addSublayer(emitterLayer)
        layer?.addSublayer(staticLayer)

        monitor = ChristmasMotionMonitor(view: self) { [weak self] shouldAnimate in
            self?.applyMotionState(shouldAnimate)
        }
    }

    required init?(coder: NSCoder) { fatalError("not from a nib") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private var currentScale: CGFloat {
        window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
    }

    func configure(density: Int, classic: Bool, dark: Bool, reduceMotion: Bool, onScreen: Bool) {
        let next = Config(density: density, classic: classic, dark: dark)
        let changed = next != config
        config = next
        if changed {
            cellsKey = nil
            staticKey = nil
        }
        monitor.update(onScreen: onScreen, reduceMotion: reduceMotion)
        if changed {
            syncPresentation(prewarmIfStarting: false)
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        monitor.detachWindow(resetState: newWindow == nil)
        if newWindow == nil {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            emitterLayer.birthRate = 0
            emitterLayer.speed = 0
            emitterLayer.isHidden = true
            emitterLayer.emitterCells = nil
            CATransaction.commit()
            cellsKey = nil
            animating = false
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        monitor.attachWindow(window)
        let scaleHalf = quantizedScaleHalf(currentScale)
        if scaleHalf != lastScaleHalf {
            lastScaleHalf = scaleHalf
            cellsKey = nil
            staticKey = nil
        }
        syncPresentation(prewarmIfStarting: animating)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scaleHalf = quantizedScaleHalf(currentScale)
        guard scaleHalf != lastScaleHalf else { return }
        lastScaleHalf = scaleHalf
        cellsKey = nil
        staticKey = nil
        syncPresentation(prewarmIfStarting: false)
    }

    override func viewDidHide() {
        super.viewDidHide()
        monitor.refresh()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        monitor.refresh()
    }

    override func layout() {
        super.layout()
        let size = bounds.size
        let scaleHalf = quantizedScaleHalf(currentScale)
        guard size != lastBoundsSize || scaleHalf != lastScaleHalf else { return }
        lastBoundsSize = size
        lastScaleHalf = scaleHalf
        syncPresentation(prewarmIfStarting: false)
    }

    private func applyMotionState(_ shouldAnimate: Bool) {
        let wasAnimating = animating
        animating = shouldAnimate
        syncPresentation(prewarmIfStarting: shouldAnimate && !wasAnimating)
    }

    private func syncPresentation(prewarmIfStarting: Bool) {
        let size = bounds.size
        let scale = currentScale
        let scaleHalf = quantizedScaleHalf(scale)
        lastScaleHalf = scaleHalf

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        emitterLayer.frame = bounds
        emitterMask.frame = bounds
        staticLayer.frame = bounds
        staticLayer.contentsScale = scale

        guard size.width > 1, size.height > 1 else {
            emitterLayer.birthRate = 0
            emitterLayer.speed = 0
            emitterLayer.isHidden = true
            staticLayer.contents = nil
            return
        }

        if animating {
            emitterLayer.emitterPosition = CGPoint(x: size.width * 0.5, y: size.height * 0.78)
            emitterLayer.emitterSize = CGSize(width: size.width, height: max(8, size.height * 0.44))
            rebuildCellsIfNeeded(height: size.height, scale: scale, scaleHalf: scaleHalf)
            if prewarmIfStarting || emitterLayer.isHidden {
                emitterLayer.beginTime = CACurrentMediaTime() - 10.0
            }
            emitterLayer.speed = 1.0
            emitterLayer.birthRate = 1.0
            emitterLayer.isHidden = false
            staticLayer.isHidden = true
        } else {
            emitterLayer.birthRate = 0.0
            emitterLayer.speed = 0.0
            emitterLayer.isHidden = true
            renderStaticFallbackIfNeeded(size: size, scale: scale, scaleHalf: scaleHalf)
            staticLayer.isHidden = false
        }
    }

    private func rebuildCellsIfNeeded(height: CGFloat, scale: CGFloat, scaleHalf: Int) {
        let heightBucket = max(16, Int((height / 8).rounded()) * 8)
        if let current = cellsKey, current.0 == config, current.1 == scaleHalf, current.2 == heightBucket,
           emitterLayer.emitterCells != nil {
            return
        }
        guard let sprites = ChristmasSnowSpriteCache.shared.sprites(classic: config.classic, dark: config.dark, scale: scale) else {
            return
        }

        let lifetime = Float(max(5.5, Double(height) / 10.5))
        let totalBirthRate = max(0.8, Float(config.density) / lifetime)
        let classic = config.classic

        func makeCell(image: CGImage, weight: Float, velocity: CGFloat, velocityRange: CGFloat, spin: CGFloat) -> CAEmitterCell {
            let cell = CAEmitterCell()
            cell.contents = image
            cell.contentsScale = scale
            cell.birthRate = totalBirthRate * weight
            cell.lifetime = lifetime
            cell.lifetimeRange = lifetime * 0.25
            cell.velocity = velocity
            cell.velocityRange = velocityRange
            // Non-flipped macOS coords: -pi/2 is straight down.
            cell.emissionLongitude = -.pi / 2
            cell.emissionRange = .pi / 9
            cell.xAcceleration = 0.6
            cell.yAcceleration = -1.2
            cell.spin = spin
            cell.spinRange = spin == 0 ? 0 : 0.35
            cell.scale = 1.0
            cell.scaleRange = classic ? 0.20 : 0.0
            cell.alphaSpeed = -0.04
            return cell
        }

        emitterLayer.emitterCells = [
            makeCell(image: sprites.crystalPrimary, weight: 0.18, velocity: 9.5, velocityRange: 4.0, spin: classic ? 0.22 : 0),
            makeCell(image: sprites.crystalAlt, weight: 0.15, velocity: 8.5, velocityRange: 3.5, spin: classic ? -0.20 : 0),
            makeCell(image: sprites.dotPrimary, weight: 0.34, velocity: 11.0, velocityRange: 5.0, spin: 0),
            makeCell(image: sprites.dotFrosted, weight: 0.33, velocity: 10.0, velocityRange: 4.5, spin: 0),
        ]
        cellsKey = (config, scaleHalf, heightBucket)
    }

    private func renderStaticFallbackIfNeeded(size: CGSize, scale: CGFloat, scaleHalf: Int) {
        let pxW = Int((size.width * scale).rounded(.up))
        let pxH = Int((size.height * scale).rounded(.up))
        let key = StaticKey(widthPx: pxW, heightPx: pxH, scaleHalf: scaleHalf, config: config)
        guard key != staticKey else { return }
        staticKey = key

        let classic = config.classic
        let dark = config.dark
        let count = min(config.density, Self.staticFlakes.count)
        guard count > 0, let ctx = makeSRGBContext(logicalSize: size, scale: scale, antialias: classic) else {
            staticLayer.contents = nil
            return
        }

        for i in 0..<count {
            let f = Self.staticFlakes[i]
            let slot = (Double(i) + 0.15 + f.xJitter * 0.70) / Double(count)
            let cx = slot * size.width
            let cy = f.y * size.height
            let edgeFade = min(1.0, max(0.0, (1.0 - f.y) / 0.24)) * min(1.0, max(0.35, f.y / 0.10))
            guard edgeFade > 0.02 else { continue }

            if classic {
                drawStaticClassicFlake(ctx, flake: f, center: CGPoint(x: cx, y: cy), dark: dark, fade: edgeFade)
            } else {
                drawStaticPixelFlake(ctx, flake: f, center: CGPoint(x: cx, y: cy), dark: dark, fade: edgeFade)
            }
        }
        staticLayer.contents = ctx.makeImage()
    }

    private func drawStaticClassicFlake(_ ctx: CGContext, flake f: Flake, center: CGPoint, dark: Bool, fade: Double) {
        if f.isCrystal {
            let r = f.size
            let lineW = max(0.85, r * 0.19)
            ctx.setLineCap(.round)
            if dark {
                let hex = f.phase > 3.1 ? ChristmasPalette.snowMintDarkHex : ChristmasPalette.snowWhiteHex
                ctx.setStrokeColor(ChristmasPalette.cg(hex, alpha: f.opacity * fade))
                ctx.setLineWidth(lineW)
                ChristmasSnowSpriteCache.addSnowflakePath(to: ctx, center: center, radius: r, rotation: f.phase)
                ctx.strokePath()
            } else {
                ctx.setStrokeColor(ChristmasPalette.cg(ChristmasPalette.snowOutlineLightHex, alpha: 0.68 * fade))
                ctx.setLineWidth(lineW + 1.4)
                ChristmasSnowSpriteCache.addSnowflakePath(to: ctx, center: CGPoint(x: center.x, y: center.y + 0.6), radius: r, rotation: f.phase)
                ctx.strokePath()

                ctx.setStrokeColor(ChristmasPalette.cg(ChristmasPalette.snowWhiteHex, alpha: 0.96 * fade))
                ctx.setLineWidth(lineW)
                ChristmasSnowSpriteCache.addSnowflakePath(to: ctx, center: center, radius: r, rotation: f.phase)
                ctx.strokePath()
            }
        } else {
            let r = f.size
            let rect = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
            if dark {
                let hex = f.isFrosted ? ChristmasPalette.snowMintDarkHex : ChristmasPalette.snowWhiteHex
                ctx.setFillColor(ChristmasPalette.cg(hex, alpha: f.opacity * fade))
                ctx.fillEllipse(in: rect)
            } else if f.isFrosted {
                ctx.setFillColor(ChristmasPalette.cg(ChristmasPalette.snowFrostLightHex, alpha: 0.46 * fade))
                ctx.fillEllipse(in: rect)
            } else {
                let halo = rect.insetBy(dx: -0.7, dy: -0.7)
                ctx.setFillColor(ChristmasPalette.cg(ChristmasPalette.snowOutlineLightHex, alpha: 0.45 * fade))
                ctx.fillEllipse(in: halo)
                ctx.setFillColor(ChristmasPalette.cg(ChristmasPalette.snowWhiteHex, alpha: 0.92 * fade))
                ctx.fillEllipse(in: rect)
            }
        }
    }

    private func drawStaticPixelFlake(_ ctx: CGContext, flake f: Flake, center: CGPoint, dark: Bool, fade: Double) {
        let px: CGFloat = f.isCrystal ? (f.size > 5.2 ? 2.0 : 1.5) : (f.size > 2.2 ? 3.0 : 2.0)
        let x0 = center.x.rounded()
        let y0 = center.y.rounded()
        if f.isCrystal {
            let ox = (x0 - 2.5 * px).rounded()
            let oy = (y0 - 2.5 * px).rounded()
            if dark {
                let hex = f.phase > 3.1 ? ChristmasPalette.snowMintDarkHex : ChristmasPalette.snowWhiteHex
                ctx.setFillColor(ChristmasPalette.cg(hex, alpha: f.opacity * fade))
                for (gx, gy) in ChristmasSnowSpriteCache.pixelCrystalCoords {
                    ctx.fill(CGRect(x: ox + CGFloat(gx) * px, y: oy + CGFloat(gy) * px, width: px, height: px))
                }
            } else {
                ctx.setFillColor(ChristmasPalette.cg(ChristmasPalette.snowOutlineLightHex, alpha: 0.65 * fade))
                for (gx, gy) in ChristmasSnowSpriteCache.pixelCrystalCoords {
                    ctx.fill(CGRect(x: ox + CGFloat(gx) * px + 1, y: oy + CGFloat(gy) * px + 1, width: px, height: px))
                }
                ctx.setFillColor(ChristmasPalette.cg(ChristmasPalette.snowWhiteHex, alpha: 0.96 * fade))
                for (gx, gy) in ChristmasSnowSpriteCache.pixelCrystalCoords {
                    ctx.fill(CGRect(x: ox + CGFloat(gx) * px, y: oy + CGFloat(gy) * px, width: px, height: px))
                }
            }
        } else {
            let r = CGRect(x: x0, y: y0, width: px, height: px)
            if dark {
                let hex = f.isFrosted ? ChristmasPalette.snowMintDarkHex : ChristmasPalette.snowWhiteHex
                ctx.setFillColor(ChristmasPalette.cg(hex, alpha: f.opacity * fade))
                ctx.fill(r)
            } else if f.isFrosted {
                ctx.setFillColor(ChristmasPalette.cg(ChristmasPalette.snowFrostLightHex, alpha: 0.50 * fade))
                ctx.fill(r)
            } else {
                ctx.setFillColor(ChristmasPalette.cg(ChristmasPalette.snowOutlineLightHex, alpha: 0.50 * fade))
                ctx.fill(r.offsetBy(dx: 1, dy: 1))
                ctx.setFillColor(ChristmasPalette.cg(ChristmasPalette.snowWhiteHex, alpha: 0.94 * fade))
                ctx.fill(r)
            }
        }
    }
}

/// Combined winter sky gradient + snowflakes band for Settings and top chrome regions.
struct ChristmasSnowfallBand: View {
    var height: CGFloat = 76
    var density: Int = 28

    var body: some View {
        ZStack(alignment: .top) {
            ChristmasWinterSky(height: height)
            ChristmasSnowflakesLayer(height: height, density: density)
        }
        .frame(height: height)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - Fairy Lights (static wire + Core Animation GPU alternating opacity)

/// Delicate fairy lights strip directly under `MainBar` (Classic: 14pt curved wire + glowing bulbs; Pixel: 8pt 4×4 pixel dots).
/// Uses a static wire layer plus two alternating bulb layers animated purely on the GPU via `CABasicAnimation`.
struct ChristmasFairyLightsStrip: View {
    @Environment(\.interfaceLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.onScreen) private var onScreen

    var body: some View {
        let height: CGFloat = look.isClassic ? 14 : 8
        ChristmasFairyLightsRepresentable(
            height: height,
            classic: look.isClassic,
            dark: scheme == .dark,
            reduceMotion: reduceMotion,
            onScreen: onScreen
        )
        .frame(height: height)
        .frame(maxWidth: .infinity)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct ChristmasFairyLightsRepresentable: NSViewRepresentable {
    let height: CGFloat
    let classic: Bool
    let dark: Bool
    let reduceMotion: Bool
    let onScreen: Bool

    func makeNSView(context: Context) -> ChristmasFairyLightsNSView {
        ChristmasFairyLightsNSView()
    }

    func updateNSView(_ view: ChristmasFairyLightsNSView, context: Context) {
        view.configure(
            classic: classic,
            dark: dark,
            reduceMotion: reduceMotion,
            onScreen: onScreen
        )
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ChristmasFairyLightsNSView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 0, height: height)
    }
}

@MainActor
private final class ChristmasFairyLightsNSView: NSView {
    private struct RenderKey: Equatable {
        let widthPx: Int
        let heightPx: Int
        let scaleHalf: Int
        let classic: Bool
        let dark: Bool
    }

    private let wireLayer = CALayer()
    private let evenBulbsLayer = CALayer()
    private let oddBulbsLayer = CALayer()
    private var monitor: ChristmasMotionMonitor!

    private var classic = true
    private var dark = false
    private var animating = false
    private var lastBoundsSize: CGSize = .zero
    private var lastScaleHalf: Int = 0
    private var renderKey: RenderKey?

    private static let twinkleKey = "christmas.fairy.twinkle"

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        clipsToBounds = true
        layer?.masksToBounds = true

        for sub in [wireLayer, evenBulbsLayer, oddBulbsLayer] {
            sub.contentsGravity = .resize
            layer?.addSublayer(sub)
        }

        monitor = ChristmasMotionMonitor(view: self) { [weak self] shouldAnimate in
            self?.applyMotionState(shouldAnimate)
        }
    }

    required init?(coder: NSCoder) { fatalError("not from a nib") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private var currentScale: CGFloat {
        window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
    }

    func configure(classic: Bool, dark: Bool, reduceMotion: Bool, onScreen: Bool) {
        let changed = self.classic != classic || self.dark != dark
        self.classic = classic
        self.dark = dark
        if changed { renderKey = nil }
        monitor.update(onScreen: onScreen, reduceMotion: reduceMotion)
        if changed {
            syncLayers()
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        monitor.detachWindow(resetState: newWindow == nil)
        if newWindow == nil {
            stopAnimations()
            animating = false
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        monitor.attachWindow(window)
        let scaleHalf = quantizedScaleHalf(currentScale)
        if scaleHalf != lastScaleHalf {
            lastScaleHalf = scaleHalf
            renderKey = nil
        }
        syncLayers()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scaleHalf = quantizedScaleHalf(currentScale)
        guard scaleHalf != lastScaleHalf else { return }
        lastScaleHalf = scaleHalf
        renderKey = nil
        syncLayers()
    }

    override func viewDidHide() {
        super.viewDidHide()
        monitor.refresh()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        monitor.refresh()
    }

    override func layout() {
        super.layout()
        let size = bounds.size
        let scaleHalf = quantizedScaleHalf(currentScale)
        guard size != lastBoundsSize || scaleHalf != lastScaleHalf else { return }
        lastBoundsSize = size
        lastScaleHalf = scaleHalf
        syncLayers()
    }

    private func applyMotionState(_ shouldAnimate: Bool) {
        animating = shouldAnimate
        updateAnimations()
    }

    private func syncLayers() {
        let size = bounds.size
        let scale = currentScale
        let scaleHalf = quantizedScaleHalf(scale)
        lastScaleHalf = scaleHalf

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for sub in [wireLayer, evenBulbsLayer, oddBulbsLayer] {
            sub.frame = bounds
            sub.contentsScale = scale
        }

        if size.width <= 12 || size.height <= 1 {
            wireLayer.contents = nil
            evenBulbsLayer.contents = nil
            oddBulbsLayer.contents = nil
            renderKey = nil
            CATransaction.commit()
            stopAnimations()
            return
        }

        let pxW = Int((size.width * scale).rounded(.up))
        let pxH = Int((size.height * scale).rounded(.up))
        let key = RenderKey(widthPx: pxW, heightPx: pxH, scaleHalf: scaleHalf, classic: classic, dark: dark)
        if key != renderKey {
            renderKey = key
            let rendered = renderBitmaps(size: size, scale: scale)
            wireLayer.contents = rendered.wire
            evenBulbsLayer.contents = rendered.even
            oddBulbsLayer.contents = rendered.odd
        }
        CATransaction.commit()
        updateAnimations()
    }

    private func updateAnimations() {
        guard animating, bounds.width > 12, bounds.height > 1 else {
            stopAnimations()
            return
        }
        guard evenBulbsLayer.animation(forKey: Self.twinkleKey) == nil else { return }
        evenBulbsLayer.add(makeTwinkleAnimation(from: 1.0, to: 0.62), forKey: Self.twinkleKey)
        oddBulbsLayer.add(makeTwinkleAnimation(from: 0.62, to: 1.0), forKey: Self.twinkleKey)
    }

    private func stopAnimations() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        evenBulbsLayer.removeAllAnimations()
        oddBulbsLayer.removeAllAnimations()
        evenBulbsLayer.opacity = 1.0
        oddBulbsLayer.opacity = 1.0
        CATransaction.commit()
    }

    private func makeTwinkleAnimation(from: Float, to: Float) -> CABasicAnimation {
        let anim = CABasicAnimation(keyPath: "opacity")
        anim.fromValue = from
        anim.toValue = to
        anim.duration = 2.4
        anim.autoreverses = true
        anim.repeatCount = .infinity
        anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        anim.isRemovedOnCompletion = false
        return anim
    }

    private func renderBitmaps(size: CGSize, scale: CGFloat) -> (wire: CGImage?, even: CGImage?, odd: CGImage?) {
        let antialias = classic
        guard
            let wireCtx = makeSRGBContext(logicalSize: size, scale: scale, antialias: antialias),
            let evenCtx = makeSRGBContext(logicalSize: size, scale: scale, antialias: antialias),
            let oddCtx = makeSRGBContext(logicalSize: size, scale: scale, antialias: antialias)
        else { return (nil, nil, nil) }

        let bulbsHex = dark ? ChristmasPalette.bulbsDarkHex : ChristmasPalette.bulbsLightHex

        if classic {
            let wireHex = dark ? ChristmasPalette.wireDarkHex : ChristmasPalette.wireLightHex
            let wireAlpha: CGFloat = dark ? 0.24 : 0.22
            let span: CGFloat = 76

            wireCtx.setStrokeColor(ChristmasPalette.cg(wireHex, alpha: wireAlpha))
            wireCtx.setLineWidth(0.9)
            wireCtx.setLineCap(.round)
            wireCtx.move(to: CGPoint(x: 0, y: 1.5))
            var x: CGFloat = 0
            while x < size.width {
                let next = min(x + span, size.width)
                let mid = (x + next) * 0.5
                let dip: CGFloat = 6.0 * ((next - x) / span)
                wireCtx.addQuadCurve(to: CGPoint(x: next, y: 1.5), control: CGPoint(x: mid, y: 1.5 + dip))
                x = next
            }
            wireCtx.strokePath()

            // Hanging bulbs spaced gracefully along the scalloped wire.
            let spacing: CGFloat = 38
            var bx: CGFloat = 20
            var idx = 0
            wireCtx.setFillColor(ChristmasPalette.cg(wireHex, alpha: min(1.0, wireAlpha * 2.2)))
            while bx < size.width - 14 {
                let t = (bx.truncatingRemainder(dividingBy: span)) / span
                let wireY = 1.5 + 2 * (1 - t) * t * 6.0
                let bulbHex = bulbsHex[idx % bulbsHex.count]
                let target = (idx % 2 == 0) ? evenCtx : oddCtx

                // Tiny socket on the static wire layer.
                wireCtx.fill(CGRect(x: bx - 1.2, y: wireY - 0.3, width: 2.4, height: 2.0))

                // Subtle halo glow.
                let haloRect = CGRect(x: bx - 5.5, y: wireY + 0.5, width: 11, height: 11)
                target.setFillColor(ChristmasPalette.cg(bulbHex, alpha: dark ? 0.34 : 0.18))
                target.fillEllipse(in: haloRect)

                // Teardrop / oval bulb.
                let bulbRect = CGRect(x: bx - 2.3, y: wireY + 1.5, width: 4.6, height: 6.2)
                target.setFillColor(ChristmasPalette.cg(bulbHex, alpha: 0.95))
                target.fillEllipse(in: bulbRect)

                // Specular highlight.
                let glint = CGRect(x: bx - 0.9, y: wireY + 2.6, width: 1.3, height: 1.6)
                target.setFillColor(ChristmasPalette.cg(ChristmasPalette.snowWhiteHex, alpha: dark ? 0.65 : 0.72))
                target.fillEllipse(in: glint)

                bx += spacing
                idx += 1
            }
        } else {
            // Pixel mode: 1px crisp wire + 4×4 pixel holiday bulbs.
            let wireHex = dark ? ChristmasPalette.pixelWireDarkHex : ChristmasPalette.pixelWireLightHex
            let socketHex = dark ? ChristmasPalette.pixelSocketDarkHex : ChristmasPalette.pixelSocketLightHex
            wireCtx.setFillColor(ChristmasPalette.cg(wireHex, alpha: dark ? 0.75 : 0.85))
            wireCtx.fill(CGRect(x: 0, y: 1, width: size.width, height: 1))

            let spacing: CGFloat = 28
            var bx: CGFloat = 14
            var idx = 0
            wireCtx.setFillColor(ChristmasPalette.cg(socketHex, alpha: 0.55))
            while bx < size.width - 10 {
                let x = bx.rounded()
                let bulbHex = bulbsHex[idx % bulbsHex.count]
                let target = (idx % 2 == 0) ? evenCtx : oddCtx

                // 2×1 socket on the static wire layer.
                wireCtx.fill(CGRect(x: x - 1, y: 2, width: 2, height: 1))

                if dark {
                    target.setFillColor(ChristmasPalette.cg(bulbHex, alpha: 0.26))
                    target.fill(CGRect(x: x - 3, y: 2, width: 6, height: 6))
                }
                // 4×4 pixel bulb + 1×1 white glint.
                target.setFillColor(ChristmasPalette.cg(bulbHex, alpha: 0.96))
                target.fill(CGRect(x: x - 2, y: 3, width: 4, height: 4))
                target.setFillColor(ChristmasPalette.cg(ChristmasPalette.snowWhiteHex, alpha: 0.65))
                target.fill(CGRect(x: x - 1, y: 3, width: 1, height: 1))

                bx += spacing
                idx += 1
            }
        }

        return (wireCtx.makeImage(), evenCtx.makeImage(), oddCtx.makeImage())
    }
}

/// Thin organic snowdrift cap resting along the top inner edge of Classic cards & compose boxes.
struct ChristmasSnowdriftCap: View {
    var compact = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let dark = scheme == .dark
        let base: CGFloat = compact ? 3.2 : 4.6
        let crestHigh: CGFloat = compact ? 1.5 : 2.1
        let crestLow: CGFloat = compact ? 0.8 : 1.1
        let capHeight: CGFloat = compact ? 6.5 : 9
        Canvas { context, size in
            guard size.width > 12 else { return }
            let w = size.width
            let segments = max(3, min(7, Int((w / 85).rounded())))
            let step = w / CGFloat(segments)

            var fill = Path()
            fill.move(to: CGPoint(x: 0, y: 0))
            fill.addLine(to: CGPoint(x: w, y: 0))
            fill.addLine(to: CGPoint(x: w, y: base + 0.9))

            var edge = Path()
            edge.move(to: CGPoint(x: w, y: base + 0.9))

            // Gently undulating natural snow mounds from right back to left.
            for i in stride(from: segments, through: 1, by: -1) {
                let x1 = CGFloat(i) * step
                let x0 = CGFloat(i - 1) * step
                let mid = (x0 + x1) * 0.5
                let crest: CGFloat = (i % 2 == 0) ? crestHigh : crestLow
                let yEnd: CGFloat = (i == 1) ? (base + 1.0) : (base + ((i % 2 == 0) ? -0.7 : 0.35))
                let cpY = base + crest
                fill.addQuadCurve(to: CGPoint(x: x0, y: yEnd), control: CGPoint(x: mid, y: cpY))
                edge.addQuadCurve(to: CGPoint(x: x0, y: yEnd), control: CGPoint(x: mid, y: cpY))
            }
            fill.closeSubpath()

            if dark {
                context.fill(fill, with: .color(ChristmasPalette.driftDark.opacity(0.22)))
                context.stroke(edge, with: .color(ChristmasPalette.driftDark.opacity(0.28)), lineWidth: 0.65)
            } else {
                // Soft sky-blue glaze under pure-white snow so drifts read vividly on bright cards.
                var under = edge
                under = under.applying(CGAffineTransform(translationX: 0, y: 0.85))
                context.stroke(under, with: .color(ChristmasPalette.driftShadowLight.opacity(0.22)), lineWidth: 1.6)
                context.fill(fill, with: .color(ChristmasPalette.driftLight.opacity(0.97)))
                context.stroke(edge, with: .color(ChristmasPalette.driftShadowLight.opacity(0.48)), lineWidth: 0.75)
            }
        }
        .frame(height: capHeight)
        .frame(maxWidth: .infinity)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

extension View {
    /// Adds a subtle Classic snowdrift cap along the top inner edge of a rounded container when Christmas theme is active.
    func christmasSnowdrift(radius: CGFloat, compact: Bool = false) -> some View {
        modifier(ChristmasSnowdriftModifier(radius: radius, compact: compact))
    }
}

private struct ChristmasSnowdriftModifier: ViewModifier {
    let radius: CGFloat
    let compact: Bool
    @Environment(\.interfaceLook) private var look
    @Environment(\.holidayTheme) private var holidayTheme

    func body(content: Content) -> some View {
        content.overlay(alignment: .top) {
            if look.isClassic, holidayTheme.isChristmas {
                ChristmasSnowdriftCap(compact: compact)
                    .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
                    .allowsHitTesting(false)
            }
        }
    }
}

/// Compact non-intrusive top bar holiday badge (`❄ Merry Christmas` in Classic / `* XMAS *` in Pixel).
struct ChristmasBarPill: View {
    @Environment(\.interfaceLook) private var look
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if look.isClassic {
            HStack(spacing: 4) {
                Image(systemName: "snowflake")
                    .font(.system(size: 9.5, weight: .semibold))
                Text("Merry Christmas")
                    .font(.system(size: 10.5, weight: .medium))
            }
            .foregroundStyle(Color.signal)
            .padding(.horizontal, 8)
            .frame(height: 19)
            .background(Capsule().fill(Color.signal.opacity(scheme == .dark ? 0.18 : 0.10)))
            .overlay(Capsule().strokeBorder(Color.signal.opacity(scheme == .dark ? 0.34 : 0.24), lineWidth: 0.6))
            .fixedSize()
            .allowsHitTesting(false)
            .accessibilityLabel("Merry Christmas")
        } else {
            Text("* XMAS *")
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(Color.signal)
                .padding(.horizontal, 6)
                .frame(height: 18)
                .background(Look.raised)
                .overlay(Rectangle().strokeBorder(Color.signal.opacity(0.60), lineWidth: 1))
                .fixedSize()
                .allowsHitTesting(false)
                .accessibilityLabel("Christmas")
        }
    }
}

/// Santa hat perched on every `RoomFaceView` member avatar (`side >= 18`):
/// - Classic: tilted vector hat with red gradient cone, highlight, fluffy white brim, and left-drooping pom-pom
/// - Pixel: 12×8 crisp pixel sprite perched cleanly on top of the square avatar, leaving `YOU` and top-right `↺` clear
struct ChristmasSantaHat: View {
    let side: CGFloat
    let classic: Bool

    var body: some View {
        if classic {
            classicHat
        } else {
            pixelHat
        }
    }

    private var classicHat: some View {
        let w = side * 1.08
        let h = side * 0.66
        return Canvas { context, size in
            let W = size.width
            let H = size.height

            // Soft shadow under the fur brim where it rests on the avatar crown.
            var shadow = Path()
            shadow.move(to: CGPoint(x: W * 0.22, y: H * 0.78))
            shadow.addQuadCurve(to: CGPoint(x: W * 0.87, y: H * 0.80), control: CGPoint(x: W * 0.56, y: H * 0.66))
            shadow.addQuadCurve(to: CGPoint(x: W * 0.22, y: H * 0.78), control: CGPoint(x: W * 0.55, y: H * 0.94))
            context.fill(shadow, with: .color(Color.black.opacity(0.18)))

            // Red cone curving gracefully up and drooping down to the left (keeping top-right clear for `↺`).
            var cone = Path()
            cone.move(to: CGPoint(x: W * 0.26, y: H * 0.70))
            cone.addCurve(
                to: CGPoint(x: W * 0.54, y: H * 0.08),
                control1: CGPoint(x: W * 0.26, y: H * 0.28),
                control2: CGPoint(x: W * 0.40, y: H * 0.06)
            )
            cone.addCurve(
                to: CGPoint(x: W * 0.83, y: H * 0.72),
                control1: CGPoint(x: W * 0.70, y: H * 0.12),
                control2: CGPoint(x: W * 0.80, y: H * 0.44)
            )
            cone.closeSubpath()

            // Drooping left tail connecting upper crown to the left pom-pom.
            var tail = Path()
            tail.move(to: CGPoint(x: W * 0.47, y: H * 0.11))
            tail.addQuadCurve(to: CGPoint(x: W * 0.13, y: H * 0.46), control: CGPoint(x: W * 0.20, y: H * 0.14))
            tail.addLine(to: CGPoint(x: W * 0.27, y: H * 0.53))
            tail.addQuadCurve(to: CGPoint(x: W * 0.53, y: H * 0.26), control: CGPoint(x: W * 0.36, y: H * 0.30))
            tail.closeSubpath()

            let grad = GraphicsContext.Shading.linearGradient(
                Gradient(colors: [ChristmasPalette.hatRedLight, ChristmasPalette.hatRedDark]),
                startPoint: CGPoint(x: W * 0.30, y: H * 0.10),
                endPoint: CGPoint(x: W * 0.82, y: H * 0.76)
            )
            context.fill(tail, with: grad)
            context.fill(cone, with: grad)

            // Subtle upper-left specular highlight along the cone.
            var glint = Path()
            glint.move(to: CGPoint(x: W * 0.36, y: H * 0.52))
            glint.addQuadCurve(to: CGPoint(x: W * 0.53, y: H * 0.18), control: CGPoint(x: W * 0.38, y: H * 0.26))
            context.stroke(glint, with: .color(ChristmasPalette.hatHighlight.opacity(0.45)),
                           style: StrokeStyle(lineWidth: max(1.0, W * 0.045), lineCap: .round))

            // Fluffy white scalloped brim hugging the avatar's top arc.
            let puffs: [(CGFloat, CGFloat, CGFloat)] = [
                (0.28, 0.74, 0.12),
                (0.40, 0.71, 0.13),
                (0.54, 0.70, 0.135),
                (0.68, 0.72, 0.13),
                (0.80, 0.75, 0.115),
            ]
            for (px, py, pr) in puffs {
                let r = W * pr
                let shadeRect = CGRect(x: W * px - r, y: H * py - r + 1.0, width: r * 2, height: r * 2)
                context.fill(Path(ellipseIn: shadeRect), with: .color(ChristmasPalette.hatFurShade))
            }
            for (px, py, pr) in puffs {
                let r = W * pr * 0.94
                let rect = CGRect(x: W * px - r, y: H * py - r, width: r * 2, height: r * 2)
                context.fill(Path(ellipseIn: rect), with: .color(ChristmasPalette.hatFur))
            }

            // Plump left-drooping white pom-pom.
            let pr = W * 0.125
            let pomCenter = CGPoint(x: W * 0.14, y: H * 0.49)
            context.fill(
                Path(ellipseIn: CGRect(x: pomCenter.x - pr, y: pomCenter.y - pr + 0.8, width: pr * 2, height: pr * 2)),
                with: .color(ChristmasPalette.hatFurShade)
            )
            context.fill(
                Path(ellipseIn: CGRect(x: pomCenter.x - pr * 0.94, y: pomCenter.y - pr * 0.94, width: pr * 1.88, height: pr * 1.88)),
                with: .color(ChristmasPalette.hatFur)
            )
        }
        .frame(width: w, height: h)
        .offset(x: -side * 0.05, y: -h * 0.56)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    // 12×8 crisp pixel Santa hat bitmap:
    // `.` clear, `R` bright red, `D` shaded red, `W` white fur & left pom-pom, `S` fur shadow.
    private static let pixelRows: [String] = [
        ".....RRR....",
        "...RRRRRD...",
        "..RRRRRRRD..",
        ".WWRRRRRRD..",
        "WWS.RRRRRDD.",
        ".S.WWWWWWWW.",
        "..WWWWWWWWWS",
        "..SSSSSSSSS.",
    ]

    private var pixelHat: some View {
        let px: CGFloat = side >= 28 ? 2.0 : (side >= 22 ? 1.75 : 1.5)
        let w = 12 * px
        let h = 8 * px
        return Canvas { context, _ in
            for (y, row) in Self.pixelRows.enumerated() {
                for (x, ch) in row.enumerated() where ch != "." {
                    let color: Color = switch ch {
                    case "R": ChristmasPalette.pixelHatRed
                    case "D": ChristmasPalette.pixelHatDark
                    case "W": ChristmasPalette.pixelHatFur
                    default: ChristmasPalette.pixelHatShade
                    }
                    let rect = CGRect(x: CGFloat(x) * px, y: CGFloat(y) * px, width: px, height: px)
                    context.fill(Path(rect), with: .color(color))
                }
            }
        }
        .frame(width: w, height: h)
        // Sit the white brim cleanly along the top edge of the square avatar (leaving `YOU` and top-right `↺` clear).
        .offset(x: -px * 0.5, y: -5.5 * px)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
