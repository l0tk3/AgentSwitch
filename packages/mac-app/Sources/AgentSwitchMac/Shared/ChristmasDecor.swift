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

/// Soft seasonal sky gradient wash along top window chrome and non-terminal page headers.
struct ChristmasWinterSky: View {
    var height: CGFloat = 78
    @Environment(\.colorScheme) private var scheme
    @Environment(\.holidayTheme) private var holidayTheme

    var body: some View {
        let dark = scheme == .dark
        let topColor: Color = holidayTheme.isNewYear
            ? (dark ? NewYearPalette.skyTopDark : NewYearPalette.skyTopLight)
            : (dark ? ChristmasPalette.skyTopDark : ChristmasPalette.skyTopLight)
        let midColor: Color = holidayTheme.isNewYear
            ? (dark ? NewYearPalette.skyMidDark : NewYearPalette.skyMidLight)
            : (dark ? ChristmasPalette.skyMidDark : ChristmasPalette.skyMidLight)
        LinearGradient(
            stops: [
                .init(color: topColor.opacity(dark ? 0.66 : 0.60), location: 0.0),
                .init(color: midColor.opacity(dark ? 0.34 : 0.30), location: 0.42),
                .init(color: midColor.opacity(dark ? 0.09 : 0.08), location: 0.76),
                .init(color: Color.clear, location: 1.0),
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
            center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            },
            center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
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
        let appActive = NSApp?.isActive ?? true
        return ChristmasMotionPolicy.shouldAnimate(
            previewOnly: AppDelegate.previewOnly,
            reduceMotion: reduced,
            lowPowerMode: lowPower,
            onScreen: onScreen,
            windowVisible: windowVisible,
            windowMiniaturized: windowMiniaturized,
            appActive: appActive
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

/// Combined seasonal sky gradient + snowflakes (Christmas) or aerial fireworks (New Year's Day).
/// Set `includeSky: false` for sub-bands below a header that already owns `ChristmasWinterSky` so no horizontal
/// or column-edge tint discontinuity appears beneath the garland.
struct ChristmasSnowfallBand: View {
    var height: CGFloat = 76
    var density: Int = 28
    var backdropSoft: Bool = false
    var includeSky: Bool = true
    @Environment(\.holidayTheme) private var holidayTheme

    var body: some View {
        ZStack(alignment: .top) {
            if includeSky {
                ChristmasWinterSky(height: height)
            }
            if holidayTheme.isNewYear {
                NewYearFireworksLayer(height: height, backdropSoft: backdropSoft)
            } else {
                ChristmasSnowflakesLayer(height: height, density: density)
            }
        }
        .frame(height: height)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - New Year Aerial Fireworks (Pure GPU 3-level CAEmitterLayer physics particles + sRGB sprite cache)

/// Pre-rendered padded sRGB spark sprite cache shared across all `NewYearFireworksNSView` emitters.
/// Uses a single soft radial glow (Classic) or crisp pixel square (Pixel) per `(classic, dark, scale)` so
/// Core Animation never drops texture slots across nested sub-emitters and never hits HDR ColorSync lookups.
@MainActor
private final class NewYearFireworkSpriteCache {
    struct Key: Hashable {
        let classic: Bool
        let dark: Bool
        let scaleHalf: Int
    }

    static let shared = NewYearFireworkSpriteCache()
    private var cache: [Key: CGImage] = [:]

    func sparkSprite(classic: Bool, dark: Bool, scale: CGFloat) -> CGImage? {
        let scaleHalf = quantizedScaleHalf(scale)
        let key = Key(classic: classic, dark: dark, scaleHalf: scaleHalf)
        if let hit = cache[key] { return hit }
        let renderScale = CGFloat(scaleHalf) / 2.0
        guard let built = renderSprite(classic: classic, dark: dark, scale: renderScale) else { return nil }
        if cache.count >= 16 { cache.removeAll(keepingCapacity: true) }
        cache[key] = built
        return built
    }

    private func renderSprite(classic: Bool, dark: Bool, scale: CGFloat) -> CGImage? {
        if classic {
            let side: CGFloat = 32.0
            guard let ctx = makeSRGBContext(logicalSize: CGSize(width: side, height: side), scale: scale, antialias: true) else {
                return nil
            }
            let center = CGPoint(x: side * 0.5, y: side * 0.5)
            // 12.5% transparent outer margin prevents Core Animation edge-clamping into visible squares.
            let radius = side * 0.44
            let colors: CFArray = dark
                ? [
                    NewYearPalette.cg(0xFFFFFF, alpha: 1.0),
                    NewYearPalette.cg(0xFFFFFF, alpha: 0.92),
                    NewYearPalette.cg(0xFFFFFF, alpha: 0.44),
                    NewYearPalette.cg(0xFFFFFF, alpha: 0.09),
                    NewYearPalette.cg(0xFFFFFF, alpha: 0.0),
                  ] as CFArray
                : [
                    NewYearPalette.cg(0xFFFFFF, alpha: 1.0),
                    NewYearPalette.cg(0xFFFFFF, alpha: 0.96),
                    NewYearPalette.cg(0xFFFFFF, alpha: 0.62),
                    NewYearPalette.cg(0xFFFFFF, alpha: 0.14),
                    NewYearPalette.cg(0xFFFFFF, alpha: 0.0),
                  ] as CFArray
            if let grad = CGGradient(colorsSpace: ChristmasPalette.sRGB, colors: colors, locations: [0.0, 0.24, 0.50, 0.80, 1.0]) {
                ctx.drawRadialGradient(grad, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [])
            }
            return ctx.makeImage()
        } else {
            let side: CGFloat = 12.0
            guard let ctx = makeSRGBContext(logicalSize: CGSize(width: side, height: side), scale: scale, antialias: false) else {
                return nil
            }
            ctx.setFillColor(NewYearPalette.cg(0xFFFFFF, alpha: 1.0))
            ctx.fill(CGRect(x: 3.0, y: 3.0, width: 6.0, height: 6.0))
            return ctx.makeImage()
        }
    }
}

private struct NewYearFireworksLayer: View {
    var height: CGFloat = 76
    var backdropSoft: Bool = false
    @Environment(\.interfaceLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.onScreen) private var onScreen

    var body: some View {
        NewYearFireworksRepresentable(
            height: height,
            backdropSoft: backdropSoft,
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

private struct NewYearFireworksRepresentable: NSViewRepresentable {
    let height: CGFloat
    let backdropSoft: Bool
    let classic: Bool
    let dark: Bool
    let reduceMotion: Bool
    let onScreen: Bool

    func makeNSView(context: Context) -> NewYearFireworksNSView {
        NewYearFireworksNSView()
    }

    func updateNSView(_ view: NewYearFireworksNSView, context: Context) {
        view.configure(classic: classic, dark: dark, backdropSoft: backdropSoft, reduceMotion: reduceMotion, onScreen: onScreen)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NewYearFireworksNSView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 0, height: height)
    }
}

/// Process-wide continuous phase & rolling seed generator for newly created or rebuilt `CAEmitterLayer`s.
/// Keeps initial prewarm strictly bounded in `[minPrewarm, minPrewarm + phaseSpan)` so switching tabs or
/// opening a new window picks up smoothly mid-show without fast-forwarding unbounded elapsed time on frame 1.
@MainActor
enum NewYearFireworksClock {
    static let processStart: CFTimeInterval = CACurrentMediaTime()
    static let phaseSpan: CFTimeInterval = 6.0

    static func initialPhase(
        now: CFTimeInterval = CACurrentMediaTime(),
        referenceStart: CFTimeInterval? = nil,
        minPrewarm: CFTimeInterval,
        channelOffset: CFTimeInterval,
        baseSeed: UInt32
    ) -> (beginTime: CFTimeInterval, seed: UInt32) {
        let elapsed = max(0.0, now - (referenceStart ?? processStart))
        let total = elapsed + channelOffset
        let cycle = UInt64(floor(total / phaseSpan))
        let offsetInCycle = total.truncatingRemainder(dividingBy: phaseSpan)
        let prewarm = minPrewarm + offsetInCycle
        let mixed = UInt32(truncatingIfNeeded: UInt64(baseSeed) &+ cycle &* 0x9E37_79B9)
        let seed = mixed == 0 ? (baseSeed | 1) : mixed
        return (beginTime: now - prewarm, seed: seed)
    }
}

@MainActor
final class NewYearFireworksNSView: NSView {
    private struct Config: Equatable {
        let classic: Bool
        let dark: Bool
        let backdropSoft: Bool
    }

    private struct StaticKey: Equatable {
        let widthPx: Int
        let heightPx: Int
        let scaleHalf: Int
        let config: Config
    }

    private struct EmitterCellsKey: Equatable {
        let heightPx: Int
        let scaleHalf: Int
        let config: Config
    }

    private enum PlaybackState: Equatable {
        case uninitialized
        case running
        case paused
    }

    private struct PaletteSpec {
        let main: UInt32
        let trail: UInt32
        let rateWeight: Float
        let phaseOffset: CFTimeInterval
        let seed: UInt32
    }

    private struct StaticBurstSpec {
        let xFraction: CGFloat
        let yFraction: CGFloat
        let scale: CGFloat
        let paletteIndex: Int
        let seed: UInt64
    }

    private static let darkPalettes: [PaletteSpec] = [
        PaletteSpec(main: NewYearPalette.fireworkGoldDarkHex, trail: 0xFFAA52, rateWeight: 1.00, phaseOffset: 0.00, seed: 202701),
        PaletteSpec(main: NewYearPalette.fireworkCrimsonDarkHex, trail: 0xFFD068, rateWeight: 0.85, phaseOffset: 0.55, seed: 202702),
        PaletteSpec(main: NewYearPalette.fireworkCyanDarkHex, trail: 0xC8F0FF, rateWeight: 0.76, phaseOffset: 1.15, seed: 202703),
        PaletteSpec(main: NewYearPalette.fireworkRoseDarkHex, trail: 0xFF8AA8, rateWeight: 0.70, phaseOffset: 1.75, seed: 202704),
    ]

    private static let lightPalettes: [PaletteSpec] = [
        PaletteSpec(main: NewYearPalette.fireworkGoldLightHex, trail: 0xD8961E, rateWeight: 1.00, phaseOffset: 0.00, seed: 202711),
        PaletteSpec(main: NewYearPalette.fireworkCrimsonLightHex, trail: 0xD8761A, rateWeight: 0.85, phaseOffset: 0.55, seed: 202712),
        PaletteSpec(main: NewYearPalette.fireworkCyanLightHex, trail: 0x4A7ED4, rateWeight: 0.76, phaseOffset: 1.15, seed: 202713),
        PaletteSpec(main: NewYearPalette.fireworkRoseLightHex, trail: 0xCC7622, rateWeight: 0.70, phaseOffset: 1.75, seed: 202714),
    ]

    // Static fallback specs (Reduce Motion / Low Power / preview-only): weighted to the same open corridors as live emitters.
    private static let tallStaticSpecs: [StaticBurstSpec] = [
        StaticBurstSpec(xFraction: 0.56, yFraction: 0.30, scale: 0.78, paletteIndex: 2, seed: 0x2027_0001),
        StaticBurstSpec(xFraction: 0.69, yFraction: 0.44, scale: 1.00, paletteIndex: 1, seed: 0x2027_0002),
        StaticBurstSpec(xFraction: 0.81, yFraction: 0.28, scale: 0.94, paletteIndex: 3, seed: 0x2027_0003),
        StaticBurstSpec(xFraction: 0.91, yFraction: 0.46, scale: 0.84, paletteIndex: 0, seed: 0x2027_0004),
    ]

    private static let mediumStaticSpecs: [StaticBurstSpec] = [
        StaticBurstSpec(xFraction: 0.18, yFraction: 0.38, scale: 0.96, paletteIndex: 0, seed: 0x2027_0011),
        StaticBurstSpec(xFraction: 0.52, yFraction: 0.30, scale: 0.82, paletteIndex: 2, seed: 0x2027_0012),
        StaticBurstSpec(xFraction: 0.83, yFraction: 0.40, scale: 0.92, paletteIndex: 1, seed: 0x2027_0013),
    ]

    private static let slimStaticSpecs: [StaticBurstSpec] = [
        StaticBurstSpec(xFraction: 0.19, yFraction: 0.46, scale: 0.94, paletteIndex: 0, seed: 0x2027_0021),
        StaticBurstSpec(xFraction: 0.31, yFraction: 0.44, scale: 0.84, paletteIndex: 2, seed: 0x2027_0022),
        StaticBurstSpec(xFraction: 0.68, yFraction: 0.44, scale: 0.84, paletteIndex: 3, seed: 0x2027_0023),
        StaticBurstSpec(xFraction: 0.79, yFraction: 0.46, scale: 0.92, paletteIndex: 1, seed: 0x2027_0024),
    ]

    private static let emitterCount = 4

    let staticLayer = CALayer()
    private let animContainer = CALayer()
    private let fadeMask = CAGradientLayer()
    var emitterLayers: [CAEmitterLayer] = []
    private var monitor: ChristmasMotionMonitor!

    private var config = Config(classic: true, dark: true, backdropSoft: false)
    private var animating = false
    private var playbackState: PlaybackState = .uninitialized
    private var lastBoundsSize: CGSize = .zero
    private var lastScaleHalf: Int = 0
    private var staticKey: StaticKey?
    private var emitterCellsKey: EmitterCellsKey?
    var nowProvider: () -> CFTimeInterval = { CACurrentMediaTime() }

    private static func activeStaticSpecs(for height: CGFloat, width: CGFloat) -> [StaticBurstSpec] {
        if height < 64 {
            if width < 760 {
                return [
                    StaticBurstSpec(xFraction: 0.24, yFraction: 0.42, scale: 0.90, paletteIndex: 0, seed: 0x2027_0031),
                    StaticBurstSpec(xFraction: 0.76, yFraction: 0.42, scale: 0.88, paletteIndex: 1, seed: 0x2027_0032),
                ]
            }
            return slimStaticSpecs
        }
        if height < 120 {
            return mediumStaticSpecs
        }
        return tallStaticSpecs
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        clipsToBounds = true
        layer?.masksToBounds = true

        fadeMask.startPoint = CGPoint(x: 0.5, y: 1.0)
        fadeMask.endPoint = CGPoint(x: 0.5, y: 0.0)
        fadeMask.colors = [
            NewYearPalette.cg(0xFFFFFF, alpha: 0.35),
            NewYearPalette.cg(0xFFFFFF, alpha: 1.0),
            NewYearPalette.cg(0xFFFFFF, alpha: 0.94),
            NewYearPalette.cg(0xFFFFFF, alpha: 0.0),
        ]
        fadeMask.locations = [0.0, 0.08, 0.78, 1.0]

        staticLayer.contentsGravity = .resize
        animContainer.mask = fadeMask
        animContainer.isHidden = true

        for _ in 0..<Self.emitterCount {
            let em = CAEmitterLayer()
            // `.rectangle` (thin horizontal strip) preserves standard `emissionLongitude = +.pi/2` straight UP on macOS.
            em.emitterShape = .rectangle
            em.birthRate = 0
            em.speed = 0
            em.isHidden = true
            animContainer.addSublayer(em)
            emitterLayers.append(em)
        }

        layer?.addSublayer(staticLayer)
        layer?.addSublayer(animContainer)

        monitor = ChristmasMotionMonitor(view: self) { [weak self] shouldAnimate in
            self?.applyMotionState(shouldAnimate)
        }
    }

    required init?(coder: NSCoder) { fatalError("not from a nib") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private var currentScale: CGFloat {
        window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
    }

    func configure(classic: Bool, dark: Bool, backdropSoft: Bool, reduceMotion: Bool, onScreen: Bool) {
        let next = Config(classic: classic, dark: dark, backdropSoft: backdropSoft)
        let changed = next != config
        config = next
        if changed {
            staticKey = nil
            emitterCellsKey = nil
        }
        monitor.update(onScreen: onScreen, reduceMotion: reduceMotion)
        if changed {
            syncPresentation()
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        monitor.detachWindow(resetState: newWindow == nil)
        if newWindow == nil {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            pauseEmitters(at: nowProvider())
            CATransaction.commit()
            animating = false
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        monitor.attachWindow(window)
        let scaleHalf = quantizedScaleHalf(currentScale)
        if scaleHalf != lastScaleHalf {
            lastScaleHalf = scaleHalf
            staticKey = nil
            emitterCellsKey = nil
        }
        syncPresentation()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scaleHalf = quantizedScaleHalf(currentScale)
        guard scaleHalf != lastScaleHalf else { return }
        lastScaleHalf = scaleHalf
        staticKey = nil
        emitterCellsKey = nil
        syncPresentation()
    }

    override func viewDidHide() { super.viewDidHide(); monitor.refresh() }
    override func viewDidUnhide() { super.viewDidUnhide(); monitor.refresh() }

    override func layout() {
        super.layout()
        let size = bounds.size
        let scaleHalf = quantizedScaleHalf(currentScale)
        guard size != lastBoundsSize || scaleHalf != lastScaleHalf else { return }
        lastBoundsSize = size
        lastScaleHalf = scaleHalf
        syncPresentation()
    }

    func applyMotionState(_ shouldAnimate: Bool) {
        animating = shouldAnimate
        syncPresentation()
    }

    private func syncPresentation() {
        let size = bounds.size
        let scale = currentScale
        let scaleHalf = quantizedScaleHalf(scale)
        lastScaleHalf = scaleHalf
        let now = nowProvider()

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        staticLayer.frame = bounds
        staticLayer.contentsScale = scale
        animContainer.frame = bounds
        fadeMask.frame = bounds

        guard size.width > 24, size.height > 12 else {
            staticLayer.contents = nil
            staticKey = nil
            animContainer.isHidden = true
            pauseEmitters(at: now)
            return
        }

        if animating {
            staticLayer.isHidden = true
            animContainer.isHidden = false
            updateEmitterGeometry(size: size)
            let rebuilt = rebuildEmittersIfNeeded(size: size, scale: scale, scaleHalf: scaleHalf, now: now)
            startOrResumeEmitters(rebuilt: rebuilt, now: now)
        } else {
            pauseEmitters(at: now)
            animContainer.isHidden = true
            renderStaticFallbackIfNeeded(size: size, scale: scale, scaleHalf: scaleHalf)
            staticLayer.isHidden = false
        }
    }

    /// QA1673 pause: freezes each emitter's local clock via `speed = 0` + `timeOffset` and hides the layer
    /// so switching windows stops all GPU work while preserving exact mid-air particle positions for resume.
    private func pauseEmitters(at now: CFTimeInterval) {
        switch playbackState {
        case .running:
            for em in emitterLayers {
                if em.speed != 0.0 {
                    let pausedTime = em.convertTime(now, from: nil)
                    em.speed = 0.0
                    em.timeOffset = pausedTime
                }
                em.birthRate = 0.0
                em.isHidden = true
            }
            playbackState = .paused
        case .paused, .uninitialized:
            for em in emitterLayers {
                em.birthRate = 0.0
                em.speed = 0.0
                em.isHidden = true
            }
        }
    }

    private func startOrResumeEmitters(rebuilt: Bool, now: CFTimeInterval) {
        if rebuilt || playbackState == .uninitialized {
            let palettes = config.dark ? Self.darkPalettes : Self.lightPalettes
            for (idx, em) in emitterLayers.enumerated() {
                let pal = palettes[idx % palettes.count]
                let phase = NewYearFireworksClock.initialPhase(
                    now: now,
                    minPrewarm: 2.0,
                    channelOffset: pal.phaseOffset,
                    baseSeed: pal.seed
                )
                if !rebuilt {
                    em.seed = phase.seed
                }
                em.speed = 1.0
                em.timeOffset = 0.0
                em.beginTime = phase.beginTime
                em.birthRate = 1.0
                em.isHidden = false
            }
            playbackState = .running
        } else if playbackState == .paused {
            // QA1673 resume: advance `beginTime` by pause duration (`convertTime - pausedTime`) so particles continue seamlessly.
            for em in emitterLayers {
                let pausedTime = em.timeOffset
                em.speed = 1.0
                em.timeOffset = 0.0
                em.beginTime = 0.0
                let timeSincePause = em.convertTime(now, from: nil) - pausedTime
                em.beginTime = timeSincePause
                em.birthRate = 1.0
                em.isHidden = false
            }
            playbackState = .running
        } else {
            for em in emitterLayers {
                em.isHidden = false
            }
        }
    }

    private func updateEmitterGeometry(size: CGSize) {
        let h = size.height
        let isSlim = h < 64
        let isMedium = h >= 64 && h < 120
        let launchY: CGFloat = isSlim ? 2.0 : (isMedium ? 6.0 : 10.0)
        for (idx, em) in emitterLayers.enumerated() {
            let range = launchRange(for: idx, height: h, width: size.width)
            let xMin = size.width * range.lowerBound
            let xMax = size.width * range.upperBound
            em.frame = bounds
            em.emitterShape = .rectangle
            em.emitterPosition = CGPoint(x: (xMin + xMax) * 0.5, y: launchY)
            em.emitterSize = CGSize(width: max(12.0, xMax - xMin), height: 2.0)
        }
    }

    private func launchRange(for emitterIndex: Int, height: CGFloat, width: CGFloat) -> ClosedRange<CGFloat> {
        if height < 64 {
            // Slim bars: strictly flank center title (`0.35..0.65`), `2027` pill (`<0.15`), and right tools (`>0.83`).
            let leftSide = emitterIndex % 2 == 0
            if width < 760 {
                return leftSide ? 0.20...0.30 : 0.70...0.80
            }
            return leftSide ? 0.18...0.33 : 0.67...0.80
        }
        if height < 120 {
            return 0.14...0.88
        }
        // Tall chat/record skies: launch across open right/upper sky so left chat timestamps, trust banner & read count stay clear.
        return 0.50...0.91
    }

    @discardableResult
    private func rebuildEmittersIfNeeded(size: CGSize, scale: CGFloat, scaleHalf: Int, now: CFTimeInterval) -> Bool {
        let pxH = Int((size.height * scale).rounded(.up))
        let key = EmitterCellsKey(heightPx: pxH, scaleHalf: scaleHalf, config: config)
        guard key != emitterCellsKey || emitterLayers.first?.emitterCells == nil else { return false }
        emitterCellsKey = key

        let spriteScale = CGFloat(scaleHalf) / 2.0
        guard let sprite = NewYearFireworkSpriteCache.shared.sparkSprite(classic: config.classic, dark: config.dark, scale: spriteScale) else {
            return false
        }

        let dark = config.dark
        let classic = config.classic
        let h = size.height
        let isSlim = h < 64
        let isMedium = h >= 64 && h < 120
        let palettes = dark ? Self.darkPalettes : Self.lightPalettes
        let alphaFactor: CGFloat = config.backdropSoft ? (dark ? 0.80 : 0.72) : (dark ? 0.96 : 0.88)

        // Height-calibrated physics so rockets rise smoothly into the upper third and droop cleanly inside the band.
        let flyLife: Float = isSlim ? 0.34 : (isMedium ? 0.52 : 0.68)
        let rocketVel: CGFloat = isSlim ? max(60.0, h * 1.45) : (isMedium ? h * 1.10 : h * 0.96)
        let rocketVelRange: CGFloat = h * (isSlim ? 0.18 : 0.22)
        let rocketGravity: CGFloat = -(isSlim ? h * 1.35 : (isMedium ? h * 0.62 : h * 0.46))
        let baseRate: Float = isSlim ? 0.17 : (isMedium ? 0.22 : 0.26)
        let burstVel: CGFloat = isSlim
            ? min(38.0, max(24.0, h * 0.72))
            : (isMedium ? min(70.0, max(44.0, h * 0.56)) : min(105.0, max(66.0, h * 0.54)))
        let burstGravity: CGFloat = isSlim ? -26.0 : (isMedium ? -38.0 : -50.0)
        let burstLife: Float = isSlim ? 0.92 : (isMedium ? 1.22 : 1.50)
        let burstBirthRate: Float = classic
            ? (isSlim ? 980.0 : (isMedium ? 1180.0 : 1380.0))
            : (isSlim ? 680.0 : (isMedium ? 840.0 : 960.0))

        // Scale values calibrated to sprite logical size (32pt Classic glow vs 12pt Pixel square, with `contentsScale = scale`).
        let rocketScale: CGFloat = classic
            ? (isSlim ? 0.15 : (isMedium ? 0.20 : 0.24))
            : (isSlim ? 0.36 : (isMedium ? 0.46 : 0.54))

        for (idx, em) in emitterLayers.enumerated() {
            let pal = palettes[idx % palettes.count]
            let phase = NewYearFireworksClock.initialPhase(
                now: now,
                minPrewarm: 2.0,
                channelOffset: pal.phaseOffset,
                baseSeed: pal.seed
            )

            em.renderMode = (dark && classic) ? .additive : .unordered
            em.seed = phase.seed

            // Level 1: Ascending rocket (fixed `lifetime` so 100% detonate reliably at apex; height varies via `velocityRange`).
            let rocket = CAEmitterCell()
            rocket.name = "rocket"
            rocket.contents = sprite
            rocket.contentsScale = spriteScale
            rocket.color = NewYearPalette.cg(dark ? 0xFFFFFF : pal.main, alpha: alphaFactor)
            rocket.birthRate = baseRate * pal.rateWeight
            rocket.lifetime = flyLife
            rocket.lifetimeRange = 0.0
            rocket.emissionLongitude = .pi / 2.0
            rocket.emissionRange = isSlim ? 0.10 : 0.14
            rocket.velocity = rocketVel
            rocket.velocityRange = rocketVelRange
            rocket.yAcceleration = rocketGravity
            rocket.scale = rocketScale

            // Level 2a: Silky rising golden ember tail behind the ascending rocket.
            let rocketTrail = CAEmitterCell()
            rocketTrail.name = "rocketTrail"
            rocketTrail.contents = sprite
            rocketTrail.contentsScale = spriteScale
            rocketTrail.color = NewYearPalette.cg(pal.main, alpha: (dark ? 0.72 : 0.64) * alphaFactor)
            rocketTrail.birthRate = classic ? 105.0 : 58.0
            rocketTrail.lifetime = isSlim ? 0.22 : 0.34
            rocketTrail.lifetimeRange = 0.06
            rocketTrail.velocity = isSlim ? 4.0 : 8.0
            rocketTrail.emissionLongitude = -.pi / 2.0
            rocketTrail.emissionRange = 0.24
            rocketTrail.scale = classic ? 0.90 : 0.78
            rocketTrail.scaleSpeed = classic ? -2.3 : -1.8
            rocketTrail.alphaSpeed = -2.6

            // Level 2b: 3D spherical burst sparks (wide `velocityRange` gives authentic 3D sphere depth + gravity droop).
            let burst = CAEmitterCell()
            burst.name = "burst"
            burst.contents = sprite
            burst.contentsScale = spriteScale
            burst.color = NewYearPalette.cg(pal.main, alpha: alphaFactor)
            burst.redRange = 0.10
            burst.greenRange = 0.10
            burst.blueRange = 0.08
            burst.birthRate = burstBirthRate
            burst.beginTime = Double(flyLife) - 0.042
            burst.duration = 0.04
            burst.lifetime = burstLife
            burst.lifetimeRange = burstLife * 0.24
            burst.emissionRange = .pi * 2.0
            burst.velocity = burstVel
            burst.velocityRange = burstVel * 0.56
            burst.yAcceleration = burstGravity
            burst.scale = classic ? 1.18 : 0.92
            burst.scaleRange = classic ? 0.32 : 0.22
            burst.scaleSpeed = classic ? -0.45 : -0.28
            burst.alphaRange = 0.14
            burst.alphaSpeed = -(0.88 / burstLife)

            // Level 3: Curved luminous wake left behind every flying spark (100% native Metal GPU).
            let sparkTrail = CAEmitterCell()
            sparkTrail.name = "sparkTrail"
            sparkTrail.contents = sprite
            sparkTrail.contentsScale = spriteScale
            sparkTrail.color = NewYearPalette.cg(pal.trail, alpha: (dark ? 0.76 : 0.60) * alphaFactor)
            sparkTrail.birthRate = classic ? (isSlim ? 92.0 : 115.0) : (isSlim ? 40.0 : 54.0)
            sparkTrail.lifetime = isSlim ? 0.26 : 0.38
            sparkTrail.lifetimeRange = 0.08
            sparkTrail.velocity = 2.0
            sparkTrail.yAcceleration = isSlim ? -6.0 : -12.0
            sparkTrail.scale = classic ? 0.68 : 0.70
            sparkTrail.scaleSpeed = classic ? -1.55 : -1.40
            sparkTrail.alphaSpeed = isSlim ? -2.9 : -2.25
            burst.emitterCells = [sparkTrail]

            if classic {
                // Level 2c: Brief soft atmospheric glow halo right at burst apex (Classic only).
                let flash = CAEmitterCell()
                flash.name = "flash"
                flash.contents = sprite
                flash.contentsScale = spriteScale
                flash.color = NewYearPalette.cg(dark ? 0xFFF5D8 : pal.main, alpha: (dark ? 0.22 : 0.10) * alphaFactor)
                flash.birthRate = 25.0
                flash.beginTime = Double(flyLife) - 0.042
                flash.duration = 0.04
                flash.lifetime = 0.32
                flash.velocity = 0.0
                flash.scale = isSlim ? 5.6 : 7.8
                flash.scaleSpeed = isSlim ? 3.2 : 4.8
                flash.alphaSpeed = -0.92
                rocket.emitterCells = [rocketTrail, flash, burst]
            } else {
                rocket.emitterCells = [rocketTrail, burst]
            }

            em.emitterCells = [rocket]
        }
        return true
    }

    private func staticBaseRadius(for height: CGFloat) -> CGFloat {
        if height < 64 {
            return min(18.0, max(13.5, height * 0.36))
        }
        if height < 120 {
            return min(26.0, max(17.0, height * 0.29))
        }
        return min(38.0, max(24.0, height * 0.21))
    }

    private func renderStaticFallbackIfNeeded(size: CGSize, scale: CGFloat, scaleHalf: Int) {
        let pxW = Int((size.width * scale).rounded(.up))
        let pxH = Int((size.height * scale).rounded(.up))
        let key = StaticKey(widthPx: pxW, heightPx: pxH, scaleHalf: scaleHalf, config: config)
        guard key != staticKey else { return }
        staticKey = key

        guard let ctx = makeSRGBContext(logicalSize: size, scale: scale, antialias: config.classic) else {
            staticLayer.contents = nil
            return
        }

        let dark = config.dark
        let palettes = dark ? Self.darkPalettes : Self.lightPalettes
        let baseR = staticBaseRadius(for: size.height)
        let alphaBoost: CGFloat = config.backdropSoft
            ? (dark ? 0.58 : 0.52)
            : (dark ? 0.86 : 0.78)

        for spec in Self.activeStaticSpecs(for: size.height, width: size.width) {
            let cx = size.width * spec.xFraction
            let cy = size.height * spec.yFraction
            let r = baseR * spec.scale
            let pal = palettes[spec.paletteIndex % palettes.count]

            if size.height >= 90 {
                // Soft rising comet dots below taller bursts.
                for step in 1...4 {
                    let ty = cy + r * 0.72 + CGFloat(step) * 7.5
                    let ta = alphaBoost * (0.42 - CGFloat(step) * 0.085)
                    guard ty < size.height - 4, ta > 0.04 else { break }
                    let dr: CGFloat = config.classic ? max(0.8, 1.5 - CGFloat(step) * 0.22) : 1.0
                    ctx.setFillColor(NewYearPalette.cg(pal.main, alpha: ta))
                    if config.classic {
                        ctx.fillEllipse(in: CGRect(x: cx - dr, y: ty - dr, width: dr * 2, height: dr * 2))
                    } else {
                        ctx.fill(CGRect(x: cx.rounded(), y: ty.rounded(), width: 2.0, height: 2.0))
                    }
                }
            }

            if config.classic {
                drawStaticOrganicClassicBurst(
                    ctx,
                    center: CGPoint(x: cx, y: cy),
                    radius: r,
                    dark: dark,
                    mainHex: pal.main,
                    trailHex: pal.trail,
                    alpha: alphaBoost,
                    seed: spec.seed
                )
            } else {
                let px: CGFloat = r >= 22 ? 2.5 : (r >= 16 ? 2.0 : 1.5)
                drawStaticOrganicPixelBurst(
                    ctx,
                    center: CGPoint(x: cx, y: cy),
                    radius: r,
                    px: px,
                    dark: dark,
                    mainHex: pal.main,
                    trailHex: pal.trail,
                    alpha: alphaBoost,
                    seed: spec.seed
                )
            }
        }

        // Sparse delicate 4-point starlight glints between bursts.
        let starFracs: [(CGFloat, CGFloat, CGFloat)] = [
            (0.06, 0.28, 3.0), (0.24, 0.22, 3.4), (0.44, 0.26, 2.8),
            (0.66, 0.24, 3.4), (0.86, 0.22, 2.8), (0.94, 0.34, 3.0),
        ]
        let goldHex = dark ? NewYearPalette.fireworkGoldDarkHex : NewYearPalette.fireworkGoldLightHex
        for (xf, yf, sr) in starFracs {
            let sx = size.width * xf
            let sy = size.height * yf
            let edgeFade = max(0.0, min(1.0, (1.0 - yf) / 0.30))
            if config.classic {
                drawClassic4PtStar(ctx, center: CGPoint(x: sx, y: sy), radius: sr, color: NewYearPalette.cg(goldHex, alpha: 0.44 * edgeFade))
            } else {
                let px: CGFloat = 1.5
                let ox = sx.rounded()
                let oy = sy.rounded()
                ctx.setFillColor(NewYearPalette.cg(goldHex, alpha: 0.48 * edgeFade))
                for (dx, dy) in [(0, -1), (-1, 0), (0, 0), (1, 0), (0, 1)] {
                    ctx.fill(CGRect(x: ox + CGFloat(dx) * px, y: oy + CGFloat(dy) * px, width: px, height: px))
                }
            }
        }

        staticLayer.contents = ctx.makeImage()
    }

    /// Organic 3D scattered luminous spark cluster for Reduce Motion / Low Power / preview-only static mode
    /// (matches the soft particle aesthetic of the live `CAEmitterLayer` without stiff symmetrical spokes).
    private func drawStaticOrganicClassicBurst(
        _ ctx: CGContext,
        center: CGPoint,
        radius r: CGFloat,
        dark: Bool,
        mainHex: UInt32,
        trailHex: UInt32,
        alpha: CGFloat,
        seed: UInt64
    ) {
        let coreHex = dark ? NewYearPalette.fireworkCoreDarkHex : NewYearPalette.fireworkCoreLightHex
        let haloR = r * 0.72
        let haloColors = [
            NewYearPalette.cg(coreHex, alpha: (dark ? 0.28 : 0.14) * alpha),
            NewYearPalette.cg(mainHex, alpha: (dark ? 0.12 : 0.06) * alpha),
            NewYearPalette.cg(mainHex, alpha: 0.0),
        ] as CFArray
        if let grad = CGGradient(colorsSpace: ChristmasPalette.sRGB, colors: haloColors, locations: [0.0, 0.46, 1.0]) {
            ctx.drawRadialGradient(grad, startCenter: center, startRadius: 0, endCenter: center, endRadius: haloR, options: [])
        }

        var state = seed ^ 0x9E37_79B9_7F4A_7C15
        func nextUnit() -> CGFloat {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return CGFloat((state >> 33) & 0x7FFF_FFFF) / CGFloat(0x7FFF_FFFF)
        }

        let count = r >= 24 ? 36 : 26
        ctx.setLineCap(.round)
        for i in 0..<count {
            let baseAngle = (Double(i) / Double(count)) * Double.pi * 2.0
            let ang = baseAngle + Double(nextUnit() - 0.5) * 0.36
            // 3D spherical projection gives natural near/far depth instead of a flat circular ring.
            let z = nextUnit() * 2.0 - 1.0
            let sphereR = sqrt(max(0.0, 1.0 - z * z))
            let dist = r * (0.28 + 0.76 * sphereR * (0.82 + nextUnit() * 0.26))
            let dx = CGFloat(cos(ang)), dy = CGFloat(sin(ang))
            let droop = (dist / max(1, r)) * r * 0.22 * (0.75 + nextUnit() * 0.5)

            let head = CGPoint(x: center.x + dx * dist, y: center.y + dy * dist + droop)
            let tailFactor: CGFloat = 0.58 + nextUnit() * 0.16
            let tail = CGPoint(x: center.x + dx * dist * tailFactor, y: center.y + dy * dist * tailFactor + droop * 0.45)

            let sparkAlpha = alpha * (0.48 + 0.52 * sphereR)
            ctx.setStrokeColor(NewYearPalette.cg(trailHex, alpha: sparkAlpha * (dark ? 0.54 : 0.46)))
            ctx.setLineWidth(max(0.8, r * 0.045))
            ctx.move(to: tail)
            ctx.addLine(to: head)
            ctx.strokePath()

            let dotR = max(0.95, r * (0.042 + 0.036 * nextUnit()))
            let dotHex = nextUnit() < 0.28 ? coreHex : mainHex
            ctx.setFillColor(NewYearPalette.cg(dotHex, alpha: sparkAlpha))
            ctx.fillEllipse(in: CGRect(x: head.x - dotR, y: head.y - dotR, width: dotR * 2, height: dotR * 2))
        }
    }

    private func drawStaticOrganicPixelBurst(
        _ ctx: CGContext,
        center: CGPoint,
        radius r: CGFloat,
        px: CGFloat,
        dark: Bool,
        mainHex: UInt32,
        trailHex: UInt32,
        alpha: CGFloat,
        seed: UInt64
    ) {
        let coreHex = dark ? NewYearPalette.fireworkCoreDarkHex : NewYearPalette.fireworkCoreLightHex
        var state = seed ^ 0xA24B_AED4_963E_E407
        func nextUnit() -> CGFloat {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return CGFloat((state >> 33) & 0x7FFF_FFFF) / CGFloat(0x7FFF_FFFF)
        }
        func put(_ pt: CGPoint, _ hex: UInt32, _ a: CGFloat) {
            let sx = (pt.x / px).rounded() * px
            let sy = (pt.y / px).rounded() * px
            ctx.setFillColor(NewYearPalette.cg(hex, alpha: a))
            ctx.fill(CGRect(x: sx, y: sy, width: px, height: px))
        }
        put(center, coreHex, alpha * 0.92)
        let count = r >= 22 ? 26 : 18
        for i in 0..<count {
            let ang = (Double(i) / Double(count)) * Double.pi * 2.0 + Double(nextUnit() - 0.5) * 0.35
            let z = nextUnit() * 2.0 - 1.0
            let sphereR = sqrt(max(0.0, 1.0 - z * z))
            let dist = r * (0.28 + 0.72 * sphereR)
            let dx = CGFloat(cos(ang)), dy = CGFloat(sin(ang))
            let droop = (dist / max(1, r)) * r * 0.18
            let head = CGPoint(x: center.x + dx * dist, y: center.y + dy * dist + droop)
            let mid = CGPoint(x: center.x + dx * dist * 0.72, y: center.y + dy * dist * 0.72 + droop * 0.55)
            let sa = alpha * (0.50 + 0.48 * sphereR)
            put(mid, trailHex, sa * 0.52)
            put(head, nextUnit() < 0.25 ? coreHex : mainHex, sa)
        }
    }

    private func drawClassic4PtStar(_ ctx: CGContext, center: CGPoint, radius r: CGFloat, color: CGColor) {
        ctx.setFillColor(color)
        ctx.move(to: CGPoint(x: center.x, y: center.y - r))
        ctx.addLine(to: CGPoint(x: center.x + r * 0.28, y: center.y - r * 0.28))
        ctx.addLine(to: CGPoint(x: center.x + r, y: center.y))
        ctx.addLine(to: CGPoint(x: center.x + r * 0.28, y: center.y + r * 0.28))
        ctx.addLine(to: CGPoint(x: center.x, y: center.y + r))
        ctx.addLine(to: CGPoint(x: center.x - r * 0.28, y: center.y + r * 0.28))
        ctx.addLine(to: CGPoint(x: center.x - r, y: center.y))
        ctx.addLine(to: CGPoint(x: center.x - r * 0.28, y: center.y - r * 0.28))
        ctx.closePath()
        ctx.fillPath()
    }
}

// MARK: - Fairy Lights / Champagne Garland (static wire + Core Animation GPU alternating opacity)

/// Delicate seasonal garland directly under `MainBar` (Christmas fairy lights or New Year champagne diamond charms).
/// Uses a static wire layer plus two alternating charm layers animated purely on the GPU via `CABasicAnimation`.
struct ChristmasFairyLightsStrip: View {
    static func height(classic: Bool) -> CGFloat { classic ? 14 : 8 }

    @Environment(\.interfaceLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.holidayTheme) private var holidayTheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.onScreen) private var onScreen

    var body: some View {
        let height = Self.height(classic: look.isClassic)
        ChristmasFairyLightsRepresentable(
            height: height,
            classic: look.isClassic,
            dark: scheme == .dark,
            newYear: holidayTheme.isNewYear,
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
    let newYear: Bool
    let reduceMotion: Bool
    let onScreen: Bool

    func makeNSView(context: Context) -> ChristmasFairyLightsNSView {
        ChristmasFairyLightsNSView()
    }

    func updateNSView(_ view: ChristmasFairyLightsNSView, context: Context) {
        view.configure(
            classic: classic,
            dark: dark,
            newYear: newYear,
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
        let newYear: Bool
    }

    private let wireLayer = CALayer()
    private let evenBulbsLayer = CALayer()
    private let oddBulbsLayer = CALayer()
    private var monitor: ChristmasMotionMonitor!

    private var classic = true
    private var dark = false
    private var newYear = false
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

    func configure(classic: Bool, dark: Bool, newYear: Bool, reduceMotion: Bool, onScreen: Bool) {
        let holidayChanged = self.newYear != newYear
        let changed = self.classic != classic || self.dark != dark || holidayChanged
        self.classic = classic
        self.dark = dark
        self.newYear = newYear
        if changed { renderKey = nil }
        if holidayChanged { stopAnimations() }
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
        let key = RenderKey(widthPx: pxW, heightPx: pxH, scaleHalf: scaleHalf, classic: classic, dark: dark, newYear: newYear)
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
        let dur: CFTimeInterval = newYear ? 3.2 : 2.4
        evenBulbsLayer.add(makeTwinkleAnimation(from: 1.0, to: 0.62, duration: dur), forKey: Self.twinkleKey)
        oddBulbsLayer.add(makeTwinkleAnimation(from: 0.62, to: 1.0, duration: dur), forKey: Self.twinkleKey)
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

    private func makeTwinkleAnimation(from: Float, to: Float, duration: CFTimeInterval) -> CABasicAnimation {
        let anim = CABasicAnimation(keyPath: "opacity")
        anim.fromValue = from
        anim.toValue = to
        anim.duration = duration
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

        let bulbsHex = newYear
            ? (dark ? NewYearPalette.charmsDarkHex : NewYearPalette.charmsLightHex)
            : (dark ? ChristmasPalette.bulbsDarkHex : ChristmasPalette.bulbsLightHex)

        if classic {
            let wireHex = newYear
                ? (dark ? NewYearPalette.wireDarkHex : NewYearPalette.wireLightHex)
                : (dark ? ChristmasPalette.wireDarkHex : ChristmasPalette.wireLightHex)
            let wireAlpha: CGFloat = newYear ? (dark ? 0.34 : 0.30) : (dark ? 0.24 : 0.22)
            let span: CGFloat = newYear ? 84 : 76

            wireCtx.setStrokeColor(ChristmasPalette.cg(wireHex, alpha: wireAlpha))
            wireCtx.setLineWidth(newYear ? 0.8 : 0.9)
            wireCtx.setLineCap(.round)
            wireCtx.move(to: CGPoint(x: 0, y: 1.5))
            var x: CGFloat = 0
            while x < size.width {
                let next = min(x + span, size.width)
                let mid = (x + next) * 0.5
                let dip: CGFloat = (newYear ? 5.2 : 6.0) * ((next - x) / span)
                wireCtx.addQuadCurve(to: CGPoint(x: next, y: 1.5), control: CGPoint(x: mid, y: 1.5 + dip))
                x = next
            }
            wireCtx.strokePath()

            let spacing: CGFloat = newYear ? 42 : 38
            var bx: CGFloat = 20
            var idx = 0
            wireCtx.setFillColor(ChristmasPalette.cg(wireHex, alpha: min(1.0, wireAlpha * 2.2)))
            while bx < size.width - 14 {
                let t = (bx.truncatingRemainder(dividingBy: span)) / span
                let wireY = 1.5 + 2 * (1 - t) * t * (newYear ? 5.2 : 6.0)
                let bulbHex = bulbsHex[idx % bulbsHex.count]
                let target = (idx % 2 == 0) ? evenCtx : oddCtx

                if newYear {
                    // Delicate champagne diamond & orb charms hanging along the brushed gold festoon.
                    wireCtx.fill(CGRect(x: bx - 0.6, y: wireY - 0.2, width: 1.2, height: 2.2))
                    let cy = wireY + 4.4
                    let haloRect = CGRect(x: bx - 5.0, y: cy - 5.0, width: 10.0, height: 10.0)
                    target.setFillColor(ChristmasPalette.cg(bulbHex, alpha: dark ? 0.30 : 0.18))
                    target.fillEllipse(in: haloRect)

                    if idx % 2 == 0 {
                        let r: CGFloat = 3.2
                        target.setFillColor(ChristmasPalette.cg(bulbHex, alpha: 0.94))
                        target.move(to: CGPoint(x: bx, y: cy - r))
                        target.addLine(to: CGPoint(x: bx + r * 0.72, y: cy))
                        target.addLine(to: CGPoint(x: bx, y: cy + r))
                        target.addLine(to: CGPoint(x: bx - r * 0.72, y: cy))
                        target.closePath()
                        target.fillPath()
                    } else {
                        let r: CGFloat = 2.3
                        target.setFillColor(ChristmasPalette.cg(bulbHex, alpha: 0.92))
                        target.fillEllipse(in: CGRect(x: bx - r, y: cy - r, width: r * 2, height: r * 2))
                    }
                    target.setFillColor(ChristmasPalette.cg(ChristmasPalette.snowWhiteHex, alpha: dark ? 0.72 : 0.78))
                    target.fillEllipse(in: CGRect(x: bx - 0.8, y: cy - 1.2, width: 1.3, height: 1.3))
                } else {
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
                }

                bx += spacing
                idx += 1
            }
        } else {
            // Pixel mode: 1px crisp wire + pixel holiday charms / bulbs.
            let wireHex = newYear
                ? (dark ? NewYearPalette.pixelWireDarkHex : NewYearPalette.pixelWireLightHex)
                : (dark ? ChristmasPalette.pixelWireDarkHex : ChristmasPalette.pixelWireLightHex)
            let socketHex = newYear
                ? (dark ? NewYearPalette.wireDarkHex : NewYearPalette.wireLightHex)
                : (dark ? ChristmasPalette.pixelSocketDarkHex : ChristmasPalette.pixelSocketLightHex)
            wireCtx.setFillColor(ChristmasPalette.cg(wireHex, alpha: dark ? 0.75 : 0.85))
            wireCtx.fill(CGRect(x: 0, y: 1, width: size.width, height: 1))

            let spacing: CGFloat = newYear ? 32 : 28
            var bx: CGFloat = 14
            var idx = 0
            wireCtx.setFillColor(ChristmasPalette.cg(socketHex, alpha: 0.55))
            while bx < size.width - 10 {
                let x = bx.rounded()
                let bulbHex = bulbsHex[idx % bulbsHex.count]
                let target = (idx % 2 == 0) ? evenCtx : oddCtx

                if newYear {
                    wireCtx.fill(CGRect(x: x, y: 2, width: 1, height: 1))
                    if dark {
                        target.setFillColor(ChristmasPalette.cg(bulbHex, alpha: 0.24))
                        target.fill(CGRect(x: x - 2, y: 2, width: 5, height: 5))
                    }
                    // Crisp 3×3 pixel diamond charm.
                    target.setFillColor(ChristmasPalette.cg(bulbHex, alpha: 0.96))
                    target.fill(CGRect(x: x, y: 3, width: 1, height: 1))
                    target.fill(CGRect(x: x - 1, y: 4, width: 3, height: 1))
                    target.fill(CGRect(x: x, y: 5, width: 1, height: 1))
                    target.setFillColor(ChristmasPalette.cg(ChristmasPalette.snowWhiteHex, alpha: 0.75))
                    target.fill(CGRect(x: x, y: 4, width: 1, height: 1))
                } else {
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
                }

                bx += spacing
                idx += 1
            }
        }

        return (wireCtx.makeImage(), evenCtx.makeImage(), oddCtx.makeImage())
    }
}

/// Thin seasonal cap resting along the top inner edge of Classic cards & compose boxes:
/// - Christmas: organic snowdrift mounds
/// - New Year's Day: subtle champagne-gold hairline sheen + delicate corner 4-point sparkle
struct ChristmasSnowdriftCap: View {
    var compact = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.holidayTheme) private var holidayTheme

    var body: some View {
        if holidayTheme.isNewYear {
            newYearGoldCap
        } else {
            christmasSnowCap
        }
    }

    private var newYearGoldCap: some View {
        let dark = scheme == .dark
        let capHeight: CGFloat = compact ? 10 : 12
        return Canvas { context, size in
            guard size.width > 20 else { return }
            let w = size.width
            let inset: CGFloat = compact ? 10 : 14
            var rim = Path()
            rim.move(to: CGPoint(x: inset, y: 1.2))
            rim.addLine(to: CGPoint(x: w - inset, y: 1.2))
            let gold = dark ? NewYearPalette.capGoldDark : NewYearPalette.capGoldLight
            let grad = GraphicsContext.Shading.linearGradient(
                Gradient(colors: [gold.opacity(0.0), gold.opacity(dark ? 0.52 : 0.42), gold.opacity(dark ? 0.62 : 0.48), gold.opacity(0.0)]),
                startPoint: CGPoint(x: inset, y: 1.2),
                endPoint: CGPoint(x: w - inset, y: 1.2)
            )
            context.stroke(rim, with: grad, lineWidth: compact ? 1.1 : 1.4)

            // One tiny restrained 4-point champagne sparkle near the top-right curve.
            let sx = w - inset - 4
            let sy: CGFloat = compact ? 5.2 : 6.2
            let sr: CGFloat = compact ? 2.6 : 3.2
            var star = Path()
            star.move(to: CGPoint(x: sx, y: sy - sr))
            star.addLine(to: CGPoint(x: sx + sr * 0.28, y: sy - sr * 0.28))
            star.addLine(to: CGPoint(x: sx + sr, y: sy))
            star.addLine(to: CGPoint(x: sx + sr * 0.28, y: sy + sr * 0.28))
            star.addLine(to: CGPoint(x: sx, y: sy + sr))
            star.addLine(to: CGPoint(x: sx - sr * 0.28, y: sy + sr * 0.28))
            star.addLine(to: CGPoint(x: sx - sr, y: sy))
            star.addLine(to: CGPoint(x: sx - sr * 0.28, y: sy - sr * 0.28))
            star.closeSubpath()
            context.fill(star, with: .color((dark ? NewYearPalette.capSparkDark : gold).opacity(dark ? 0.72 : 0.65)))
        }
        .frame(height: capHeight)
        .frame(maxWidth: .infinity)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var christmasSnowCap: some View {
        let dark = scheme == .dark
        let base: CGFloat = compact ? 3.2 : 4.6
        let crestHigh: CGFloat = compact ? 1.5 : 2.1
        let crestLow: CGFloat = compact ? 0.8 : 1.1
        let capHeight: CGFloat = compact ? 6.5 : 9
        return Canvas { context, size in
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
    /// Adds a subtle seasonal cap along the top inner edge of a rounded container when a holiday theme is active.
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
            if look.isClassic, holidayTheme.decorationsActive {
                ChristmasSnowdriftCap(compact: compact)
                    .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
                    .allowsHitTesting(false)
            }
        }
    }
}

/// Compact non-intrusive top bar holiday badge (`❄ Merry Christmas` / `✨ 2027` in Classic; `* XMAS *` / `* 2027 *` in Pixel).
struct ChristmasBarPill: View {
    @Environment(\.interfaceLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.holidayTheme) private var holidayTheme

    var body: some View {
        let isNewYear = holidayTheme.isNewYear
        let yearLabel = String(HolidayTheme.newYearDisplayYear())
        if look.isClassic {
            HStack(spacing: 4) {
                Image(systemName: isNewYear ? "sparkles" : "snowflake")
                    .font(.system(size: 9.5, weight: .semibold))
                Text(isNewYear ? yearLabel : "Merry Christmas")
                    .font(.system(size: 10.5, weight: .medium))
            }
            .foregroundStyle(Color.signal)
            .padding(.horizontal, 8)
            .frame(height: 19)
            .background(Capsule().fill(Color.signal.opacity(scheme == .dark ? 0.18 : 0.10)))
            .overlay(Capsule().strokeBorder(Color.signal.opacity(scheme == .dark ? 0.34 : 0.24), lineWidth: 0.6))
            .fixedSize()
            .allowsHitTesting(false)
            .accessibilityLabel(isNewYear ? "New Year's Day \(yearLabel)" : "Merry Christmas")
        } else {
            Text(isNewYear ? "* \(yearLabel) *" : "* XMAS *")
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(Color.signal)
                .padding(.horizontal, 6)
                .frame(height: 18)
                .background(Look.raised)
                .overlay(Rectangle().strokeBorder(Color.signal.opacity(0.60), lineWidth: 1))
                .fixedSize()
                .allowsHitTesting(false)
                .accessibilityLabel(isNewYear ? "New Year's Day \(yearLabel)" : "Christmas")
        }
    }
}

/// Holiday avatar ornament perched on every `RoomFaceView` member avatar (`side >= 18`):
/// - Christmas: Classic vector Santa hat + Pixel 12×8 sprite
/// - New Year's Day (S1): Luminous 4-point champagne sparkle hairpin duo along upper-left arc (`-130°`/`-92°`/`-156°`)
///   + Pixel 8×5 starlight sprite at upper-left corner, leaving `YOU` and top-right `↺` clear
struct ChristmasSantaHat: View {
    let side: CGFloat
    let classic: Bool
    @Environment(\.holidayTheme) private var holidayTheme
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if holidayTheme.isNewYear {
            if classic {
                newYearClassicStar
            } else {
                newYearPixelStar
            }
        } else {
            if classic {
                classicHat
            } else {
                pixelHat
            }
        }
    }

    private static func curved4Star(center: CGPoint, radius r: CGFloat, inner: CGFloat, rotDeg: CGFloat) -> Path {
        let rot = rotDeg * .pi / 180
        var tips: [CGPoint] = []
        tips.reserveCapacity(4)
        for k in 0..<4 {
            let a = rot - .pi / 2 + CGFloat(k) * (.pi / 2)
            tips.append(CGPoint(x: center.x + cos(a) * r, y: center.y + sin(a) * r))
        }
        var path = Path()
        path.move(to: tips[0])
        for k in 0..<4 {
            let next = tips[(k + 1) % 4]
            let midAngle = rot - .pi / 4 + CGFloat(k) * (.pi / 2)
            let ctrl = CGPoint(x: center.x + cos(midAngle) * r * inner, y: center.y + sin(midAngle) * r * inner)
            path.addQuadCurve(to: next, control: ctrl)
        }
        path.closeSubpath()
        return path
    }

    private var newYearClassicStar: some View {
        let dark = scheme == .dark
        let box = side * 1.6
        return Canvas { context, size in
            let cx = size.width * 0.5
            let cy = size.height * 0.5
            let R = side * 0.5

            // 1. Main 4-point concave champagne sparkle seated cleanly on the upper-left arc (-130 deg).
            let a1 = -130.0 * CGFloat.pi / 180.0
            let s1 = CGPoint(x: cx + cos(a1) * R * 0.96, y: cy + sin(a1) * R * 0.96)
            let r1 = R * 0.44

            // Subtle warm gold halo behind main sparkle.
            let haloGrad = GraphicsContext.Shading.radialGradient(
                Gradient(colors: [
                    NewYearPalette.starHalo.opacity(dark ? 0.24 : 0.14),
                    NewYearPalette.starHalo.opacity(0),
                ]),
                center: s1,
                startRadius: r1 * 0.15,
                endRadius: r1 * 1.15
            )
            context.fill(
                Path(ellipseIn: CGRect(x: s1.x - r1 * 1.15, y: s1.y - r1 * 1.15, width: r1 * 2.3, height: r1 * 2.3)),
                with: haloGrad
            )

            let star1 = Self.curved4Star(center: s1, radius: r1, inner: 0.22, rotDeg: -8)
            context.fill(
                star1.offsetBy(dx: 0, dy: R * 0.035),
                with: .color(NewYearPalette.starShadow.opacity(dark ? 0.28 : 0.20))
            )
            let grad1 = GraphicsContext.Shading.linearGradient(
                Gradient(colors: dark
                    ? [NewYearPalette.starTopDark, NewYearPalette.starMidDark, NewYearPalette.starBotDark]
                    : [NewYearPalette.starTopLight, NewYearPalette.starMidLight, NewYearPalette.starBotLight]),
                startPoint: CGPoint(x: s1.x, y: s1.y - r1),
                endPoint: CGPoint(x: s1.x, y: s1.y + r1)
            )
            context.fill(star1, with: grad1)

            let coreR = r1 * 0.16
            context.fill(
                Path(ellipseIn: CGRect(x: s1.x - coreR, y: s1.y - coreR, width: coreR * 2, height: coreR * 2)),
                with: .color(NewYearPalette.starCore.opacity(0.92))
            )

            // 2. Companion tiny 4-point star tucked along the arc at -92 deg.
            let a2 = -92.0 * CGFloat.pi / 180.0
            let s2 = CGPoint(x: cx + cos(a2) * R * 1.08, y: cy + sin(a2) * R * 1.08)
            let r2 = R * 0.21
            let star2 = Self.curved4Star(center: s2, radius: r2, inner: 0.24, rotDeg: 6)
            context.fill(
                star2.offsetBy(dx: 0, dy: R * 0.02),
                with: .color(NewYearPalette.starShadow.opacity(dark ? 0.26 : 0.18))
            )
            let grad2 = GraphicsContext.Shading.linearGradient(
                Gradient(colors: [NewYearPalette.starCompTop, NewYearPalette.starCompMid, NewYearPalette.starCompBot]),
                startPoint: CGPoint(x: s2.x, y: s2.y - r2),
                endPoint: CGPoint(x: s2.x, y: s2.y + r2)
            )
            context.fill(star2, with: grad2)

            // 3. Warm gold pearl dot along the arc at -156 deg.
            let a3 = -156.0 * CGFloat.pi / 180.0
            let s3 = CGPoint(x: cx + cos(a3) * R * 1.06, y: cy + sin(a3) * R * 1.06)
            let r3 = max(0.85, R * 0.068)
            context.fill(
                Path(ellipseIn: CGRect(x: s3.x - r3, y: s3.y - r3, width: r3 * 2, height: r3 * 2)),
                with: .color(dark ? NewYearPalette.starDotDark.opacity(0.90) : NewYearPalette.starDotLight.opacity(0.86))
            )
        }
        .frame(width: box, height: box)
        // Aligned via `.overlay(alignment: .top)`: top-center at avatar top-center; shifting up 0.30*side centers canvas on avatar center.
        .offset(y: -side * 0.30)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    // 8×5 crisp S1 pixel starlight duo anchored at the upper-left corner of square Pixel avatars:
    // `.` clear, `W` pearl core, `H` bright gold, `G` champagne gold, `D` warm antique gold.
    private static let newYearPixelStarRows: [String] = [
        "..H.....",
        ".HGH..H.",
        "HGWGH.G.",
        ".HGH....",
        "..D.....",
    ]

    private var newYearPixelStar: some View {
        let dark = scheme == .dark
        let px: CGFloat = side >= 28 ? 2.0 : (side >= 22 ? 1.75 : 1.5)
        let w = 8 * px
        let h = 5 * px
        return Canvas { context, _ in
            for (y, row) in Self.newYearPixelStarRows.enumerated() {
                for (x, ch) in row.enumerated() where ch != "." {
                    let color: Color = switch ch {
                    case "W": NewYearPalette.pixelStarW
                    case "H": dark ? NewYearPalette.pixelStarHDark : NewYearPalette.pixelStarHLight
                    case "G": dark ? NewYearPalette.pixelStarGDark : NewYearPalette.pixelStarGLight
                    default: dark ? NewYearPalette.pixelStarDDark : NewYearPalette.pixelStarDLight
                    }
                    let rect = CGRect(x: CGFloat(x) * px, y: CGFloat(y) * px, width: px, height: px)
                    context.fill(Path(rect), with: .color(color))
                }
            }
        }
        .frame(width: w, height: h)
        .offset(x: (w - side) * 0.5 - 1.5 * px, y: -2.5 * px)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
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
