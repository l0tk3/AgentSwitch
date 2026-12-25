import AgentSwitchKit
import SwiftUI
import UIKit

// Real frontend Christmas visual decorations for iOS (Classic + Pixel, Light + Dark):
// - Winter sky wash (skipped in `decorationsOnly` mode so custom palettes stay true) + GPU CAEmitterLayer snowfall
// - Delicate fairy lights strip using static CAShapeLayer wire + GPU CABasicAnimation twinkle (zero SwiftUI timers)
// - Organic snowdrift caps on Classic cards & compose boxes
// - Compact top bar holiday badge (`❄ Xmas` / `* XMAS *`)
// - Santa hats for every RoomFaceView member (Classic vector + Pixel 12×8 sprite)
//
// All decorative layers are strictly `allowsHitTesting(false)`, never touch raw terminal panes,
// and pause cleanly under Reduce Motion, Low Power Mode, background scenePhase, window detachment, or `-uiDemo YES`.

enum ChristmasPalette {
    // Winter sky wash
    static let skyTopLight = Color(uiColor: UIColor(rgb: 0xD2E3F4))
    static let skyMidLight = Color(uiColor: UIColor(rgb: 0xE6F0FA))
    static let skyTopDark = Color(uiColor: UIColor(rgb: 0x162A20))
    static let skyMidDark = Color(uiColor: UIColor(rgb: 0x0F1E17))

    // Snowflakes
    static let snowWhite = Color.white
    static let snowOutlineLight = Color(uiColor: UIColor(rgb: 0x8FB0D0))
    static let snowFrostLight = Color(uiColor: UIColor(rgb: 0x7BA3CB))
    static let snowMintDark = Color(uiColor: UIColor(rgb: 0xDDF4EA))

    // Fairy lights
    static let wireLightRGB: UInt32 = 0x3B526B
    static let wireDarkRGB: UInt32 = 0xA8C0B4
    static let bulbsLightRGB: [UInt32] = [0xC82834, 0xD98A00, 0x1E874B, 0x5A8EC4]
    static let bulbsDarkRGB: [UInt32] = [0xE5484D, 0xF5B942, 0x34C77B, 0xE8F3FF]

    // Snowdrift caps
    static let driftLight = Color.white
    static let driftShadowLight = Color(uiColor: UIColor(rgb: 0x8EB0D2))
    static let driftDark = Color(uiColor: UIColor(rgb: 0xEEF6F2))

    // Santa hats (Classic vector & Pixel 12×8 sprite)
    static let hatRedLight = Color(uiColor: UIColor(rgb: 0xEE3E4B))
    static let hatRedDark = Color(uiColor: UIColor(rgb: 0xB81724))
    static let hatHighlight = Color(uiColor: UIColor(rgb: 0xFF8B94))
    static let hatFur = Color(uiColor: UIColor(rgb: 0xFAF8F2))
    static let hatFurShade = Color(uiColor: UIColor(rgb: 0xD9D4C8))
    static let pixelHatRed = Color(uiColor: UIColor(rgb: 0xF03E4B))
    static let pixelHatDark = Color(uiColor: UIColor(rgb: 0xB31926))
    static let pixelHatFur = Color(uiColor: UIColor(rgb: 0xFAF8F2))
    static let pixelHatShade = Color(uiColor: UIColor(rgb: 0xDBD5C7))

    fileprivate static var isDemoSnapshot: Bool {
        #if DEBUG
        return UserDefaults.standard.bool(forKey: "uiDemo")
        #else
        return false
        #endif
    }
}

/// Soft winter sky gradient wash along top navigation chrome and non-terminal page headers.
struct ChristmasWinterSky: View {
    var height: CGFloat = 185
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let dark = scheme == .dark
        LinearGradient(
            stops: [
                .init(color: (dark ? ChristmasPalette.skyTopDark : ChristmasPalette.skyTopLight).opacity(dark ? 0.85 : 0.92), location: 0),
                .init(color: (dark ? ChristmasPalette.skyMidDark : ChristmasPalette.skyMidLight).opacity(dark ? 0.42 : 0.52), location: 0.58),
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

// MARK: - GPU Snowfall (`CAEmitterLayer` + Cached sRGB Sprites, Static Fallback)

/// Cached sRGB `CGImage` sprites shared across all `CAEmitterLayer` snow instances.
@MainActor
private enum SnowSpriteCache {
    enum Kind: String { case crystal, dot, frosted }
    private static var images: [String: CGImage] = [:]

    static func sprite(classic: Bool, dark: Bool, kind: Kind, scale: CGFloat) -> CGImage? {
        let s = max(1, Int(scale.rounded()))
        let key = "\(classic)|\(dark)|\(kind.rawValue)|\(s)"
        if let hit = images[key] { return hit }
        let format = UIGraphicsImageRendererFormat()
        format.scale = CGFloat(s)
        format.opaque = false
        format.preferredRange = .standard // sRGB
        let size: CGSize = switch (classic, kind) {
        case (true, .crystal): CGSize(width: 16, height: 16)
        case (true, _): CGSize(width: 8, height: 8)
        case (false, .crystal): CGSize(width: 12, height: 12)
        case (false, _): CGSize(width: 6, height: 6)
        }
        let img = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let cg = ctx.cgContext
            if classic {
                drawClassic(cg, size: size, dark: dark, kind: kind)
            } else {
                drawPixel(cg, size: size, dark: dark, kind: kind)
            }
        }.cgImage
        if let img { images[key] = img }
        return img
    }

    private static func drawClassic(_ cg: CGContext, size: CGSize, dark: Bool, kind: Kind) {
        let center = CGPoint(x: size.width * 0.5, y: size.height * 0.5)
        switch kind {
        case .crystal:
            let r: CGFloat = 5.4
            let path = snowflakeCGPath(center: center, radius: r)
            cg.setLineCap(.round)
            if dark {
                cg.setStrokeColor(UIColor(rgb: 0xDDF4EA).withAlphaComponent(0.72).cgColor)
                cg.setLineWidth(1.1)
                cg.addPath(path)
                cg.strokePath()
            } else {
                cg.saveGState()
                cg.translateBy(x: 0, y: 0.6)
                cg.setStrokeColor(UIColor(rgb: 0x8FB0D0).withAlphaComponent(0.68).cgColor)
                cg.setLineWidth(2.4)
                cg.addPath(path)
                cg.strokePath()
                cg.restoreGState()
                cg.setStrokeColor(UIColor.white.withAlphaComponent(0.96).cgColor)
                cg.setLineWidth(1.1)
                cg.addPath(path)
                cg.strokePath()
            }
        case .dot:
            let rect = CGRect(x: center.x - 2.0, y: center.y - 2.0, width: 4.0, height: 4.0)
            if dark {
                cg.setFillColor(UIColor.white.withAlphaComponent(0.62).cgColor)
                cg.fillEllipse(in: rect)
            } else {
                cg.setFillColor(UIColor(rgb: 0x8FB0D0).withAlphaComponent(0.45).cgColor)
                cg.fillEllipse(in: rect.insetBy(dx: -0.7, dy: -0.7))
                cg.setFillColor(UIColor.white.withAlphaComponent(0.92).cgColor)
                cg.fillEllipse(in: rect)
            }
        case .frosted:
            let rect = CGRect(x: center.x - 1.9, y: center.y - 1.9, width: 3.8, height: 3.8)
            let color = dark ? UIColor(rgb: 0xDDF4EA).withAlphaComponent(0.55) : UIColor(rgb: 0x7BA3CB).withAlphaComponent(0.50)
            cg.setFillColor(color.cgColor)
            cg.fillEllipse(in: rect)
        }
    }

    private static func drawPixel(_ cg: CGContext, size: CGSize, dark: Bool, kind: Kind) {
        switch kind {
        case .crystal:
            let px: CGFloat = 2.0
            let ox: CGFloat = 1.0, oy: CGFloat = 1.0
            let coords: [(Int, Int)] = [
                (2, 0), (1, 1), (2, 1), (3, 1), (0, 2), (1, 2), (2, 2), (3, 2), (4, 2), (1, 3), (2, 3), (3, 3), (2, 4),
            ]
            if !dark {
                cg.setFillColor(UIColor(rgb: 0x8FB0D0).withAlphaComponent(0.65).cgColor)
                for (gx, gy) in coords {
                    cg.fill(CGRect(x: ox + CGFloat(gx) * px + 1, y: oy + CGFloat(gy) * px + 1, width: px, height: px))
                }
            }
            cg.setFillColor((dark ? UIColor(rgb: 0xDDF4EA).withAlphaComponent(0.68) : UIColor.white.withAlphaComponent(0.96)).cgColor)
            for (gx, gy) in coords {
                cg.fill(CGRect(x: ox + CGFloat(gx) * px, y: oy + CGFloat(gy) * px, width: px, height: px))
            }
        case .dot:
            let r = CGRect(x: 1, y: 1, width: 3, height: 3)
            if !dark {
                cg.setFillColor(UIColor(rgb: 0x8FB0D0).withAlphaComponent(0.50).cgColor)
                cg.fill(r.offsetBy(dx: 1, dy: 1))
            }
            cg.setFillColor(UIColor.white.withAlphaComponent(dark ? 0.62 : 0.94).cgColor)
            cg.fill(r)
        case .frosted:
            let r = CGRect(x: 2, y: 2, width: 2, height: 2)
            let color = dark ? UIColor(rgb: 0xDDF4EA).withAlphaComponent(0.55) : UIColor(rgb: 0x7BA3CB).withAlphaComponent(0.52)
            cg.setFillColor(color.cgColor)
            cg.fill(r)
        }
    }

    private static func snowflakeCGPath(center: CGPoint, radius: CGFloat) -> CGPath {
        let path = CGMutablePath()
        for arm in 0..<6 {
            let a = Double(arm) * Double.pi / 3.0
            let dx = cos(a), dy = sin(a)
            path.move(to: center)
            path.addLine(to: CGPoint(x: center.x + dx * radius, y: center.y + dy * radius))
            let mid = CGPoint(x: center.x + dx * radius * 0.58, y: center.y + dy * radius * 0.58)
            let barb = radius * 0.30
            for sign in [-1.0, 1.0] {
                let ba = a + sign * Double.pi / 4.2
                path.move(to: mid)
                path.addLine(to: CGPoint(x: mid.x + cos(ba) * barb, y: mid.y + sin(ba) * barb))
            }
        }
        return path
    }
}

private final class SnowEmitterUIView: UIView {
    private let emitter = CAEmitterLayer()
    private var classic = true
    private var dark = false
    private var density = 20
    private var externallyPaused = false
    private var configuredSignature = ""

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        clipsToBounds = true
        emitter.emitterShape = .line
        emitter.renderMode = .unordered
        layer.addSublayer(emitter)
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(classic: Bool, dark: Bool, density: Int, paused: Bool) {
        self.classic = classic
        self.dark = dark
        self.density = density
        self.externallyPaused = paused
        rebuildCellsIfNeeded()
        syncPlayback()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        rebuildCellsIfNeeded()
        syncPlayback()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        emitter.frame = bounds
        emitter.emitterPosition = CGPoint(x: bounds.midX, y: -4)
        emitter.emitterSize = CGSize(width: max(1, bounds.width), height: 1)
        CATransaction.commit()
    }

    private func rebuildCellsIfNeeded() {
        let scale = window?.screen.scale ?? traitCollection.displayScale
        let effectiveScale = scale > 0 ? scale : 2.0
        let sig = "\(classic)|\(dark)|\(density)|\(Int(effectiveScale.rounded()))"
        guard sig != configuredSignature else { return }
        configuredSignature = sig

        let factor = Float(max(8, density)) / 24.0
        func makeCell(kind: SnowSpriteCache.Kind, rate: Float, velocity: CGFloat, range: CGFloat, scale: CGFloat, spin: CGFloat) -> CAEmitterCell? {
            guard let img = SnowSpriteCache.sprite(classic: classic, dark: dark, kind: kind, scale: effectiveScale) else { return nil }
            let cell = CAEmitterCell()
            cell.contents = img
            cell.contentsScale = effectiveScale
            cell.birthRate = rate * factor
            cell.lifetime = 7.5
            cell.lifetimeRange = 2.0
            cell.velocity = velocity
            cell.velocityRange = range
            cell.yAcceleration = 2.2
            cell.emissionLongitude = .pi / 2
            cell.emissionRange = .pi / 9
            cell.scale = scale
            cell.scaleRange = scale * 0.25
            cell.spin = spin
            cell.spinRange = spin
            cell.alphaSpeed = -0.11
            return cell
        }

        let cells = [
            makeCell(kind: .crystal, rate: 1.4, velocity: 18, range: 6, scale: 0.85, spin: classic ? 0.35 : 0),
            makeCell(kind: .dot, rate: 2.2, velocity: 22, range: 7, scale: 0.90, spin: 0),
            makeCell(kind: .frosted, rate: 1.8, velocity: 16, range: 6, scale: 0.85, spin: 0),
        ].compactMap { $0 }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        emitter.emitterCells = cells
        emitter.beginTime = CACurrentMediaTime() - 4.0
        CATransaction.commit()
    }

    private func syncPlayback() {
        let shouldRun = window != nil && !externallyPaused
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        emitter.birthRate = shouldRun ? 1 : 0
        emitter.speed = shouldRun ? 1 : 0
        CATransaction.commit()
    }
}

private struct SnowEmitterRepresentable: UIViewRepresentable {
    let classic: Bool
    let dark: Bool
    let density: Int
    let paused: Bool

    func makeUIView(context: Context) -> SnowEmitterUIView {
        let view = SnowEmitterUIView()
        view.configure(classic: classic, dark: dark, density: density, paused: paused)
        return view
    }

    func updateUIView(_ uiView: SnowEmitterUIView, context: Context) {
        uiView.configure(classic: classic, dark: dark, density: density, paused: paused)
    }
}

/// Crisp snowflakes layer (GPU `CAEmitterLayer` when active; deterministic static `Canvas` under Reduce Motion,
/// Low Power Mode, background, or `-uiDemo YES` snapshots).
struct ChristmasSnowflakesLayer: View {
    var height: CGFloat = 82
    var density: Int = 20
    @Environment(\.interfaceLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
    @State private var inBackground = false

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
            let y = 0.14 + next() * 0.72
            let size = isCrystal ? (3.8 + next() * 3.0) : (1.5 + next() * 1.4)
            _ = next() // preserve deterministic sequence
            _ = next()
            let phase = next() * Double.pi * 2
            let isFrosted = !isCrystal && (i % 2 == 1)
            let opacity = isCrystal ? (0.26 + next() * 0.14) : (0.18 + next() * 0.14)
            return Flake(xJitter: xJitter, y: y, size: size, phase: phase, isCrystal: isCrystal, isFrosted: isFrosted, opacity: opacity)
        }
    }()

    private var animate: Bool {
        !ChristmasPalette.isDemoSnapshot && !reduceMotion && !lowPowerMode && !inBackground && scenePhase == .active
    }

    var body: some View {
        Group {
            if animate {
                SnowEmitterRepresentable(classic: look.isClassic, dark: scheme == .dark, density: density, paused: !animate)
            } else {
                staticCanvas
            }
        }
        .frame(height: height)
        .frame(maxWidth: .infinity)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
            lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            inBackground = true
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            inBackground = false
        }
    }

    private var staticCanvas: some View {
        let dark = scheme == .dark
        let classic = look.isClassic
        let count = min(density, Self.staticFlakes.count)
        return Canvas { context, size in
            guard size.width > 1, size.height > 1, count > 0 else { return }
            for i in 0..<count {
                let f = Self.staticFlakes[i]
                let slot = (Double(i) + 0.15 + f.xJitter * 0.70) / Double(count)
                let cx = slot * size.width
                let cy = f.y * size.height
                let edgeFade = min(1.0, max(0.0, (1.0 - f.y) / 0.24)) * min(1.0, max(0.35, f.y / 0.10))
                guard edgeFade > 0.02 else { continue }
                if classic {
                    drawClassicFlake(&context, flake: f, center: CGPoint(x: cx, y: cy), dark: dark, fade: edgeFade, angle: f.phase)
                } else {
                    drawPixelFlake(&context, flake: f, center: CGPoint(x: cx, y: cy), dark: dark, fade: edgeFade)
                }
            }
        }
    }

    private func drawClassicFlake(_ context: inout GraphicsContext, flake f: Flake, center: CGPoint, dark: Bool, fade: Double, angle: Double) {
        if f.isCrystal {
            let r = f.size
            let path = Self.snowflakePath(center: center, radius: r, rotation: angle)
            let lineW = max(0.85, r * 0.19)
            if dark {
                let tint = (f.phase > 3.1 ? ChristmasPalette.snowMintDark : ChristmasPalette.snowWhite).opacity(f.opacity * fade)
                context.stroke(path, with: .color(tint), style: StrokeStyle(lineWidth: lineW, lineCap: .round))
            } else {
                let shadowPath = Self.snowflakePath(center: CGPoint(x: center.x, y: center.y + 0.6), radius: r, rotation: angle)
                context.stroke(shadowPath, with: .color(ChristmasPalette.snowOutlineLight.opacity(0.68 * fade)),
                               style: StrokeStyle(lineWidth: lineW + 1.4, lineCap: .round))
                context.stroke(path, with: .color(ChristmasPalette.snowWhite.opacity(0.96 * fade)),
                               style: StrokeStyle(lineWidth: lineW, lineCap: .round))
            }
        } else {
            let r = f.size
            let rect = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
            if dark {
                let tint = (f.isFrosted ? ChristmasPalette.snowMintDark : ChristmasPalette.snowWhite).opacity(f.opacity * fade)
                context.fill(Path(ellipseIn: rect), with: .color(tint))
            } else if f.isFrosted {
                context.fill(Path(ellipseIn: rect), with: .color(ChristmasPalette.snowFrostLight.opacity(0.48 * fade)))
            } else {
                let halo = rect.insetBy(dx: -0.7, dy: -0.7)
                context.fill(Path(ellipseIn: halo), with: .color(ChristmasPalette.snowOutlineLight.opacity(0.45 * fade)))
                context.fill(Path(ellipseIn: rect), with: .color(ChristmasPalette.snowWhite.opacity(0.92 * fade)))
            }
        }
    }

    private func drawPixelFlake(_ context: inout GraphicsContext, flake f: Flake, center: CGPoint, dark: Bool, fade: Double) {
        let px: CGFloat = f.isCrystal ? (f.size > 5.2 ? 2.0 : 1.5) : (f.size > 2.2 ? 3.0 : 2.0)
        let x0 = center.x.rounded()
        let y0 = center.y.rounded()
        if f.isCrystal {
            let coords: [(Int, Int)] = [
                (2, 0), (1, 1), (2, 1), (3, 1), (0, 2), (1, 2), (2, 2), (3, 2), (4, 2), (1, 3), (2, 3), (3, 3), (2, 4),
            ]
            let ox = (x0 - 2.5 * px).rounded()
            let oy = (y0 - 2.5 * px).rounded()
            var main = Path()
            var shadow = Path()
            for (gx, gy) in coords {
                let r = CGRect(x: ox + CGFloat(gx) * px, y: oy + CGFloat(gy) * px, width: px, height: px)
                main.addRect(r)
                shadow.addRect(r.offsetBy(dx: 1, dy: 1))
            }
            if dark {
                let tint = (f.phase > 3.1 ? ChristmasPalette.snowMintDark : ChristmasPalette.snowWhite).opacity(f.opacity * fade)
                context.fill(main, with: .color(tint))
            } else {
                context.fill(shadow, with: .color(ChristmasPalette.snowOutlineLight.opacity(0.65 * fade)))
                context.fill(main, with: .color(ChristmasPalette.snowWhite.opacity(0.96 * fade)))
            }
        } else {
            let r = CGRect(x: x0, y: y0, width: px, height: px)
            if dark {
                let tint = (f.isFrosted ? ChristmasPalette.snowMintDark : ChristmasPalette.snowWhite).opacity(f.opacity * fade)
                context.fill(Path(r), with: .color(tint))
            } else if f.isFrosted {
                context.fill(Path(r), with: .color(ChristmasPalette.snowFrostLight.opacity(0.50 * fade)))
            } else {
                context.fill(Path(r.offsetBy(dx: 1, dy: 1)), with: .color(ChristmasPalette.snowOutlineLight.opacity(0.50 * fade)))
                context.fill(Path(r), with: .color(ChristmasPalette.snowWhite.opacity(0.94 * fade)))
            }
        }
    }

    private static func snowflakePath(center: CGPoint, radius: CGFloat, rotation: Double) -> Path {
        var path = Path()
        for arm in 0..<6 {
            let a = rotation + Double(arm) * Double.pi / 3.0
            let dx = cos(a), dy = sin(a)
            path.move(to: center)
            path.addLine(to: CGPoint(x: center.x + dx * radius, y: center.y + dy * radius))
            if radius >= 4.2 {
                let mid = CGPoint(x: center.x + dx * radius * 0.58, y: center.y + dy * radius * 0.58)
                let barb = radius * 0.30
                for sign in [-1.0, 1.0] {
                    let ba = a + sign * Double.pi / 4.2
                    path.move(to: mid)
                    path.addLine(to: CGPoint(x: mid.x + cos(ba) * barb, y: mid.y + sin(ba) * barb))
                }
            }
        }
        return path
    }
}

// MARK: - GPU Fairy Lights Strip (Static Wire + `CABasicAnimation` Twinkle)

private final class FairyLightsUIView: UIView {
    private let wireLayer = CAShapeLayer()
    private let bulbsContainer = CALayer()
    private var bulbLayers: [CALayer] = []
    private var classic = true
    private var dark = false
    private var animate = true
    private var lastSignature = ""

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        clipsToBounds = false
        wireLayer.fillColor = nil
        wireLayer.lineCap = .round
        layer.addSublayer(wireLayer)
        layer.addSublayer(bulbsContainer)
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(classic: Bool, dark: Bool, animate: Bool) {
        let needsRebuild = (self.classic != classic || self.dark != dark)
        self.classic = classic
        self.dark = dark
        self.animate = animate
        if needsRebuild {
            lastSignature = ""
            rebuildLayers()
        } else {
            syncAnimations()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        rebuildLayers()
        syncAnimations()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        rebuildLayers()
    }

    private func rebuildLayers() {
        let width = bounds.width
        guard width > 12 else { return }
        let sig = "\(classic)|\(dark)|\(Int(width.rounded()))"
        guard sig != lastSignature else { return }
        lastSignature = sig

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        wireLayer.frame = bounds
        bulbsContainer.frame = bounds
        bulbLayers.forEach { $0.removeFromSuperlayer() }
        bulbLayers.removeAll(keepingCapacity: true)

        let bulbs = dark ? ChristmasPalette.bulbsDarkRGB : ChristmasPalette.bulbsLightRGB
        if classic {
            let wireColor = UIColor(rgb: dark ? ChristmasPalette.wireDarkRGB : ChristmasPalette.wireLightRGB)
                .withAlphaComponent(dark ? 0.24 : 0.22)
            let span: CGFloat = 68
            let wire = UIBezierPath()
            wire.move(to: CGPoint(x: 0, y: 1.5))
            var x: CGFloat = 0
            while x < width {
                let next = min(x + span, width)
                let mid = (x + next) * 0.5
                let dip: CGFloat = 5.5 * ((next - x) / span)
                wire.addQuadCurve(to: CGPoint(x: next, y: 1.5), controlPoint: CGPoint(x: mid, y: 1.5 + dip))
                x = next
            }
            wireLayer.path = wire.cgPath
            wireLayer.strokeColor = wireColor.cgColor
            wireLayer.lineWidth = 0.9

            let spacing: CGFloat = 34
            var bx: CGFloat = 18
            var idx = 0
            while bx < width - 12 {
                let t = (bx.truncatingRemainder(dividingBy: span)) / span
                let wireY = 1.5 + 2 * (1 - t) * t * 5.5
                let bulbUIColor = UIColor(rgb: bulbs[idx % bulbs.count])

                let container = CALayer()
                container.frame = CGRect(x: bx - 6, y: wireY - 1, width: 12, height: 13)

                let halo = CALayer()
                halo.frame = CGRect(x: 0.5, y: 1.5, width: 11, height: 11)
                halo.cornerRadius = 5.5
                halo.backgroundColor = bulbUIColor.withAlphaComponent(dark ? 0.34 : 0.18).cgColor
                container.addSublayer(halo)

                let cap = CALayer()
                cap.frame = CGRect(x: 4.8, y: 0.7, width: 2.4, height: 2.0)
                cap.backgroundColor = wireColor.withAlphaComponent(min(1, (dark ? 0.52 : 0.48))).cgColor
                container.addSublayer(cap)

                let body = CALayer()
                body.frame = CGRect(x: 3.7, y: 2.5, width: 4.6, height: 6.2)
                body.cornerRadius = 2.3
                body.backgroundColor = bulbUIColor.withAlphaComponent(0.95).cgColor
                container.addSublayer(body)

                let glint = CALayer()
                glint.frame = CGRect(x: 5.1, y: 3.6, width: 1.3, height: 1.6)
                glint.cornerRadius = 0.65
                glint.backgroundColor = UIColor.white.withAlphaComponent(dark ? 0.65 : 0.72).cgColor
                container.addSublayer(glint)

                bulbsContainer.addSublayer(container)
                bulbLayers.append(container)
                bx += spacing
                idx += 1
            }
        } else {
            let lineColor = UIColor(Theme.line).resolvedColor(with: traitCollection).withAlphaComponent(dark ? 0.75 : 0.85)
            let wire = UIBezierPath(rect: CGRect(x: 0, y: 1, width: width, height: 1))
            wireLayer.path = wire.cgPath
            wireLayer.strokeColor = nil
            wireLayer.fillColor = lineColor.cgColor

            let socketColor = UIColor(Theme.secondaryInk).resolvedColor(with: traitCollection).withAlphaComponent(0.55).cgColor
            let spacing: CGFloat = 26
            var bx: CGFloat = 13
            var idx = 0
            while bx < width - 10 {
                let x = bx.rounded()
                let bulbUIColor = UIColor(rgb: bulbs[idx % bulbs.count])

                let container = CALayer()
                container.frame = CGRect(x: x - 3, y: 2, width: 6, height: 6)

                if dark {
                    let glow = CALayer()
                    glow.frame = CGRect(x: 0, y: 0, width: 6, height: 6)
                    glow.backgroundColor = bulbUIColor.withAlphaComponent(0.26).cgColor
                    container.addSublayer(glow)
                }
                let socket = CALayer()
                socket.frame = CGRect(x: 2, y: 0, width: 2, height: 1)
                socket.backgroundColor = socketColor
                container.addSublayer(socket)

                let body = CALayer()
                body.frame = CGRect(x: 1, y: 1, width: 4, height: 4)
                body.backgroundColor = bulbUIColor.withAlphaComponent(0.96).cgColor
                container.addSublayer(body)

                let glint = CALayer()
                glint.frame = CGRect(x: 2, y: 1, width: 1, height: 1)
                glint.backgroundColor = UIColor.white.withAlphaComponent(0.65).cgColor
                container.addSublayer(glint)

                bulbsContainer.addSublayer(container)
                bulbLayers.append(container)
                bx += spacing
                idx += 1
            }
        }
        CATransaction.commit()
        syncAnimations()
    }

    private func syncAnimations() {
        let shouldRun = window != nil && animate
        for (idx, bulb) in bulbLayers.enumerated() {
            if shouldRun {
                if bulb.animation(forKey: "twinkle") == nil {
                    let anim = CABasicAnimation(keyPath: "opacity")
                    anim.fromValue = 0.62
                    anim.toValue = 1.0
                    anim.duration = 1.45 + Double(idx % 4) * 0.35
                    anim.autoreverses = true
                    anim.repeatCount = .infinity
                    anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    anim.timeOffset = Double(idx) * 0.45
                    bulb.add(anim, forKey: "twinkle")
                }
            } else {
                bulb.removeAnimation(forKey: "twinkle")
                bulb.opacity = 1.0
            }
        }
    }
}

private struct FairyLightsRepresentable: UIViewRepresentable {
    let classic: Bool
    let dark: Bool
    let animate: Bool

    func makeUIView(context: Context) -> FairyLightsUIView {
        let view = FairyLightsUIView()
        view.configure(classic: classic, dark: dark, animate: animate)
        return view
    }

    func updateUIView(_ uiView: FairyLightsUIView, context: Context) {
        uiView.configure(classic: classic, dark: dark, animate: animate)
    }
}

/// Delicate fairy lights strip directly under navigation bars (Classic: 14pt curved wire + bulbs; Pixel: 8pt 4×4 pixel dots).
/// Uses static wire + GPU `CABasicAnimation` twinkle.
struct ChristmasFairyLightsStrip: View {
    @Environment(\.interfaceLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
    @State private var inBackground = false

    private var animate: Bool {
        !ChristmasPalette.isDemoSnapshot && !reduceMotion && !lowPowerMode && !inBackground && scenePhase == .active
    }

    var body: some View {
        FairyLightsRepresentable(classic: look.isClassic, dark: scheme == .dark, animate: animate)
            .frame(height: look.isClassic ? 14 : 8)
            .frame(maxWidth: .infinity)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
                lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
                inBackground = true
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
                inBackground = false
            }
    }
}

/// Thin organic snowdrift cap resting along the top inner edge of Classic cards & compose boxes.
struct ChristmasSnowdriftCap: View {
    var compact = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let dark = scheme == .dark
        let base: CGFloat = compact ? 3.0 : 4.2
        let crestHigh: CGFloat = compact ? 1.4 : 2.0
        let crestLow: CGFloat = compact ? 0.7 : 1.0
        let capHeight: CGFloat = compact ? 6.0 : 8.5
        Canvas { context, size in
            guard size.width > 12 else { return }
            let w = size.width
            let segments = max(3, min(6, Int((w / 72).rounded())))
            let step = w / CGFloat(segments)

            var fill = Path()
            fill.move(to: CGPoint(x: 0, y: 0))
            fill.addLine(to: CGPoint(x: w, y: 0))
            fill.addLine(to: CGPoint(x: w, y: base + 0.9))

            var edge = Path()
            edge.move(to: CGPoint(x: w, y: base + 0.9))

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
    /// Adds a subtle Classic snowdrift cap along the top inner edge of a rounded container when Christmas decorations are active.
    func christmasSnowdrift(radius: CGFloat, compact: Bool = false) -> some View {
        modifier(ChristmasSnowdriftModifier(radius: radius, compact: compact))
    }

    /// Adds the delicate fairy lights strip cleanly along the top edge under the navigation bar when Christmas decorations are active.
    func christmasTopAtmosphere(lights: Bool = true) -> some View {
        modifier(ChristmasTopAtmosphereModifier(lights: lights))
    }
}

/// Full-page background: `Theme.base`, optional Pixel `Scanlines`, and (when Christmas holiday is active)
/// optional winter sky wash (skipped in `decorationsOnly` mode so custom palettes stay clean) + GPU snowfall.
struct ChristmasPageBackground: View {
    var scanlines = true
    @Environment(\.interfaceLook) private var look
    @Environment(\.activeHoliday) private var activeHoliday
    @Environment(\.holidayDecorationsOnly) private var decorationsOnly
    @Environment(\.paletteSignature) private var paletteSignature

    var body: some View {
        let _ = paletteSignature
        ZStack(alignment: .top) {
            Theme.base
            if scanlines, !look.isClassic { Scanlines() }
            if activeHoliday.decorationsActive {
                if !decorationsOnly {
                    ChristmasWinterSky(height: 200)
                }
                ChristmasSnowflakesLayer(height: 150, density: 26)
                    .padding(.top, 56)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Top-leading toolbar badge for Christmas theme, hiding the redundant iOS 26+ glass bubble so there is no double-pill.
struct ChristmasToolbarBadge: ToolbarContent {
    let active: Bool

    var body: some ToolbarContent {
        if active {
            if #available(iOS 26.0, *) {
                ToolbarItem(placement: .topBarLeading) {
                    ChristmasBarPill()
                }
                .sharedBackgroundVisibility(.hidden)
            } else {
                ToolbarItem(placement: .topBarLeading) {
                    ChristmasBarPill()
                }
            }
        }
    }
}

private struct ChristmasSnowdriftModifier: ViewModifier {
    let radius: CGFloat
    let compact: Bool
    @Environment(\.interfaceLook) private var look
    @Environment(\.activeHoliday) private var activeHoliday

    func body(content: Content) -> some View {
        content.overlay(alignment: .top) {
            if look.isClassic, activeHoliday.decorationsActive {
                ChristmasSnowdriftCap(compact: compact)
                    .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
                    .allowsHitTesting(false)
            }
        }
    }
}

private struct ChristmasTopAtmosphereModifier: ViewModifier {
    let lights: Bool
    @Environment(\.activeHoliday) private var activeHoliday

    func body(content: Content) -> some View {
        content.overlay(alignment: .top) {
            if activeHoliday.decorationsActive, lights {
                ChristmasFairyLightsStrip()
                    .allowsHitTesting(false)
            }
        }
    }
}

/// Compact non-intrusive top bar holiday badge (`❄ Xmas` in Classic / `* XMAS *` in Pixel).
struct ChristmasBarPill: View {
    @Environment(\.interfaceLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.paletteSignature) private var paletteSignature

    var body: some View {
        let _ = paletteSignature
        if look.isClassic {
            HStack(spacing: 4) {
                Image(systemName: "snowflake")
                    .font(.system(size: 10, weight: .semibold))
                Text("Xmas")
                    .font(.system(size: 11, weight: .semibold))
            }
            .foregroundStyle(Theme.signal)
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(Capsule().fill(Theme.signal.opacity(scheme == .dark ? 0.18 : 0.10)))
            .overlay(Capsule().strokeBorder(Theme.signal.opacity(scheme == .dark ? 0.34 : 0.24), lineWidth: 0.6))
            .fixedSize()
            .allowsHitTesting(false)
            .accessibilityLabel("Merry Christmas")
        } else {
            Text("* XMAS *")
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(Theme.signal)
                .padding(.horizontal, 6)
                .frame(height: 20)
                .background(Theme.raised)
                .overlay(Rectangle().strokeBorder(Theme.signal.opacity(0.60), lineWidth: 1))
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

            var shadow = Path()
            shadow.move(to: CGPoint(x: W * 0.22, y: H * 0.78))
            shadow.addQuadCurve(to: CGPoint(x: W * 0.87, y: H * 0.80), control: CGPoint(x: W * 0.56, y: H * 0.66))
            shadow.addQuadCurve(to: CGPoint(x: W * 0.22, y: H * 0.78), control: CGPoint(x: W * 0.55, y: H * 0.94))
            context.fill(shadow, with: .color(Color.black.opacity(0.18)))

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

            var glint = Path()
            glint.move(to: CGPoint(x: W * 0.36, y: H * 0.52))
            glint.addQuadCurve(to: CGPoint(x: W * 0.53, y: H * 0.18), control: CGPoint(x: W * 0.38, y: H * 0.26))
            context.stroke(glint, with: .color(ChristmasPalette.hatHighlight.opacity(0.45)),
                           style: StrokeStyle(lineWidth: max(1.0, W * 0.045), lineCap: .round))

            let puffs: [(CGFloat, CGFloat, CGFloat)] = [
                (0.28, 0.74, 0.12), (0.40, 0.71, 0.13), (0.54, 0.70, 0.135), (0.68, 0.72, 0.13), (0.80, 0.75, 0.115),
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
        let px: CGFloat = side >= 48 ? 3.5 : (side >= 28 ? 2.0 : (side >= 22 ? 1.75 : 1.5))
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
        .offset(x: -px * 0.5, y: -5.5 * px)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
