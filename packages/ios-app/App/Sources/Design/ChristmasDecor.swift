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
            && !UserDefaults.standard.bool(forKey: "uiDemoAnimate")
        #else
        return false
        #endif
    }
}

/// Named colour tokens for New Year's Day decorative accents (Dark: Midnight Champagne; Light L1: Morning Frost & Gold).
enum NewYearPalette {
    // Midnight / Morning Frost sky wash (zero yellow tint in Light L1)
    static let skyTopLight = Color(uiColor: UIColor(rgb: 0xD9E4F5))
    static let skyMidLight = Color(uiColor: UIColor(rgb: 0xECF1FA))
    static let skyTopDark = Color(uiColor: UIColor(rgb: 0x162242))
    static let skyMidDark = Color(uiColor: UIColor(rgb: 0x0E152B))

    // Aerial fireworks & starlight bursts
    static let fireworkCoreDarkRGB: UInt32 = 0xFFFBE6
    static let fireworkGoldDarkRGB: UInt32 = 0xFFD257
    static let fireworkCrimsonDarkRGB: UInt32 = 0xFF6478
    static let fireworkCyanDarkRGB: UInt32 = 0x6BE0FF
    static let fireworkRoseDarkRGB: UInt32 = 0xFFB067
    static let fireworkCoreLightRGB: UInt32 = 0xFFFDF2
    static let fireworkGoldLightRGB: UInt32 = 0xC8820E
    static let fireworkCrimsonLightRGB: UInt32 = 0xD43648
    static let fireworkCyanLightRGB: UInt32 = 0x2456B0
    static let fireworkRoseLightRGB: UInt32 = 0xB8528C

    // Champagne garland charms
    static let wireLightRGB: UInt32 = 0xB89342
    static let wireDarkRGB: UInt32 = 0xD4AF5A
    static let charmsLightRGB: [UInt32] = [0xC68A1C, 0xC93545, 0x24468E, 0xD49B24]
    static let charmsDarkRGB: [UInt32] = [0xF5C451, 0xFFF5D8, 0xFF5A6E, 0x6AD8FF]

    // Subtle card gold hairline cap
    static let capGoldLight = Color(uiColor: UIColor(rgb: 0xC68A1C))
    static let capGoldDark = Color(uiColor: UIColor(rgb: 0xF5C451))
    static let capSparkDark = Color(uiColor: UIColor(rgb: 0xFFF6DC))

    // S1 Avatar Sparkle Hairpin Duo (Classic & Pixel 8×5)
    static let starHalo = Color(uiColor: UIColor(rgb: 0xF8CE56))
    static let starShadow = Color(uiColor: UIColor(rgb: 0x140E04))
    static let starTopDark = Color(uiColor: UIColor(rgb: 0xFFF8D6))
    static let starMidDark = Color(uiColor: UIColor(rgb: 0xF5C64C))
    static let starBotDark = Color(uiColor: UIColor(rgb: 0xCE921E))
    static let starTopLight = Color(uiColor: UIColor(rgb: 0xFFE88A))
    static let starMidLight = Color(uiColor: UIColor(rgb: 0xE8AE2A))
    static let starBotLight = Color(uiColor: UIColor(rgb: 0xBC7E12))
    static let starCompTop = Color(uiColor: UIColor(rgb: 0xFFFAE0))
    static let starCompMid = Color(uiColor: UIColor(rgb: 0xF4C452))
    static let starCompBot = Color(uiColor: UIColor(rgb: 0xC88E20))
    static let starCore = Color(uiColor: UIColor(rgb: 0xFFFDF0))
    static let starDotDark = Color(uiColor: UIColor(rgb: 0xFFECA8))
    static let starDotLight = Color(uiColor: UIColor(rgb: 0xD6981C))
    static let pixelStarW = Color(uiColor: UIColor(rgb: 0xFFFDF0))
    static let pixelStarHDark = Color(uiColor: UIColor(rgb: 0xFFE999))
    static let pixelStarHLight = Color(uiColor: UIColor(rgb: 0xFFE07A))
    static let pixelStarGDark = Color(uiColor: UIColor(rgb: 0xF5C451))
    static let pixelStarGLight = Color(uiColor: UIColor(rgb: 0xE5AC2E))
    static let pixelStarDDark = Color(uiColor: UIColor(rgb: 0xC98D1E))
    static let pixelStarDLight = Color(uiColor: UIColor(rgb: 0xB57A10))
}

/// Soft seasonal sky gradient wash along top navigation chrome and non-terminal page headers.
struct ChristmasWinterSky: View {
    var height: CGFloat = 185
    @Environment(\.colorScheme) private var scheme
    @Environment(\.activeHoliday) private var activeHoliday

    var body: some View {
        let dark = scheme == .dark
        let topColor = activeHoliday.isNewYear
            ? (dark ? NewYearPalette.skyTopDark : NewYearPalette.skyTopLight)
            : (dark ? ChristmasPalette.skyTopDark : ChristmasPalette.skyTopLight)
        let midColor = activeHoliday.isNewYear
            ? (dark ? NewYearPalette.skyMidDark : NewYearPalette.skyMidLight)
            : (dark ? ChristmasPalette.skyMidDark : ChristmasPalette.skyMidLight)
        LinearGradient(
            stops: [
                .init(color: topColor.opacity(dark ? 0.85 : 0.90), location: 0),
                .init(color: midColor.opacity(dark ? 0.42 : 0.50), location: 0.58),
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
    private var newYear = false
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

    func configure(classic: Bool, dark: Bool, newYear: Bool, animate: Bool) {
        let needsRebuild = (self.classic != classic || self.dark != dark || self.newYear != newYear)
        self.classic = classic
        self.dark = dark
        self.newYear = newYear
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
        let sig = "\(classic)|\(dark)|\(newYear)|\(Int(width.rounded()))"
        guard sig != lastSignature else { return }
        lastSignature = sig

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        wireLayer.frame = bounds
        bulbsContainer.frame = bounds
        bulbLayers.forEach { $0.removeFromSuperlayer() }
        bulbLayers.removeAll(keepingCapacity: true)

        let bulbs = newYear
            ? (dark ? NewYearPalette.charmsDarkRGB : NewYearPalette.charmsLightRGB)
            : (dark ? ChristmasPalette.bulbsDarkRGB : ChristmasPalette.bulbsLightRGB)
        if classic {
            let wireRGB = newYear
                ? (dark ? NewYearPalette.wireDarkRGB : NewYearPalette.wireLightRGB)
                : (dark ? ChristmasPalette.wireDarkRGB : ChristmasPalette.wireLightRGB)
            let wireColor = UIColor(rgb: wireRGB)
                .withAlphaComponent(newYear ? (dark ? 0.34 : 0.30) : (dark ? 0.24 : 0.22))
            let span: CGFloat = newYear ? 76 : 68
            let wire = UIBezierPath()
            wire.move(to: CGPoint(x: 0, y: 1.5))
            var x: CGFloat = 0
            while x < width {
                let next = min(x + span, width)
                let mid = (x + next) * 0.5
                let dip: CGFloat = (newYear ? 4.8 : 5.5) * ((next - x) / span)
                wire.addQuadCurve(to: CGPoint(x: next, y: 1.5), controlPoint: CGPoint(x: mid, y: 1.5 + dip))
                x = next
            }
            wireLayer.path = wire.cgPath
            wireLayer.strokeColor = wireColor.cgColor
            wireLayer.lineWidth = newYear ? 0.8 : 0.9

            let spacing: CGFloat = newYear ? 38 : 34
            var bx: CGFloat = 18
            var idx = 0
            while bx < width - 12 {
                let t = (bx.truncatingRemainder(dividingBy: span)) / span
                let wireY = 1.5 + 2 * (1 - t) * t * (newYear ? 4.8 : 5.5)
                let bulbUIColor = UIColor(rgb: bulbs[idx % bulbs.count])

                let container = CALayer()
                container.frame = CGRect(x: bx - 6, y: wireY - 1, width: 12, height: 13)

                let halo = CALayer()
                halo.frame = CGRect(x: 0.5, y: 1.5, width: 11, height: 11)
                halo.cornerRadius = 5.5
                halo.backgroundColor = bulbUIColor.withAlphaComponent(dark ? 0.30 : 0.18).cgColor
                container.addSublayer(halo)

                if newYear {
                    let stem = CALayer()
                    stem.frame = CGRect(x: 5.4, y: 0.8, width: 1.2, height: 2.2)
                    stem.backgroundColor = wireColor.withAlphaComponent(min(1, dark ? 0.58 : 0.52)).cgColor
                    container.addSublayer(stem)

                    let charm = CALayer()
                    if idx % 2 == 0 {
                        charm.frame = CGRect(x: 3.8, y: 3.2, width: 4.4, height: 4.4)
                        charm.transform = CATransform3DMakeRotation(.pi / 4, 0, 0, 1)
                        charm.cornerRadius = 0.6
                    } else {
                        charm.frame = CGRect(x: 3.8, y: 3.4, width: 4.4, height: 4.4)
                        charm.cornerRadius = 2.2
                    }
                    charm.backgroundColor = bulbUIColor.withAlphaComponent(0.94).cgColor
                    container.addSublayer(charm)

                    let glint = CALayer()
                    glint.frame = CGRect(x: 5.2, y: 4.4, width: 1.3, height: 1.3)
                    glint.cornerRadius = 0.65
                    glint.backgroundColor = UIColor.white.withAlphaComponent(dark ? 0.72 : 0.78).cgColor
                    container.addSublayer(glint)
                } else {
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
                }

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
            let spacing: CGFloat = newYear ? 30 : 26
            var bx: CGFloat = 13
            var idx = 0
            while bx < width - 10 {
                let x = bx.rounded()
                let bulbUIColor = UIColor(rgb: bulbs[idx % bulbs.count])

                let container = CALayer()
                container.frame = CGRect(x: x - 3, y: 2, width: 6, height: 6)

                if newYear {
                    if dark {
                        let glow = CALayer()
                        glow.frame = CGRect(x: 0.5, y: 0.5, width: 5, height: 5)
                        glow.backgroundColor = bulbUIColor.withAlphaComponent(0.24).cgColor
                        container.addSublayer(glow)
                    }
                    let stem = CALayer()
                    stem.frame = CGRect(x: 2.5, y: 0, width: 1, height: 1)
                    stem.backgroundColor = socketColor
                    container.addSublayer(stem)

                    let topPx = CALayer()
                    topPx.frame = CGRect(x: 2.5, y: 1, width: 1, height: 3)
                    topPx.backgroundColor = bulbUIColor.withAlphaComponent(0.96).cgColor
                    container.addSublayer(topPx)

                    let midPx = CALayer()
                    midPx.frame = CGRect(x: 1.5, y: 2, width: 3, height: 1)
                    midPx.backgroundColor = bulbUIColor.withAlphaComponent(0.96).cgColor
                    container.addSublayer(midPx)

                    let glint = CALayer()
                    glint.frame = CGRect(x: 2.5, y: 2, width: 1, height: 1)
                    glint.backgroundColor = UIColor.white.withAlphaComponent(0.75).cgColor
                    container.addSublayer(glint)
                } else {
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
                }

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
                    anim.duration = (newYear ? 2.4 : 1.45) + Double(idx % 4) * 0.40
                    anim.autoreverses = true
                    anim.repeatCount = .infinity
                    anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    anim.timeOffset = Double(idx) * 0.55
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
    let newYear: Bool
    let animate: Bool

    func makeUIView(context: Context) -> FairyLightsUIView {
        let view = FairyLightsUIView()
        view.configure(classic: classic, dark: dark, newYear: newYear, animate: animate)
        return view
    }

    func updateUIView(_ uiView: FairyLightsUIView, context: Context) {
        uiView.configure(classic: classic, dark: dark, newYear: newYear, animate: animate)
    }
}

/// Delicate seasonal garland directly under navigation bars (Christmas fairy lights or New Year champagne diamond charms).
/// Uses static wire + GPU `CABasicAnimation` shimmer.
struct ChristmasFairyLightsStrip: View {
    @Environment(\.interfaceLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.activeHoliday) private var activeHoliday
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
    @State private var inBackground = false

    private var animate: Bool {
        !ChristmasPalette.isDemoSnapshot && !reduceMotion && !lowPowerMode && !inBackground && scenePhase == .active
    }

    var body: some View {
        FairyLightsRepresentable(classic: look.isClassic, dark: scheme == .dark, newYear: activeHoliday.isNewYear, animate: animate)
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

// MARK: - New Year Aerial Fireworks (Pure GPU 3-level CAEmitterLayer physics particles + sRGB Sprite Cache)

@MainActor
private enum NewYearFireworkSpriteCache {
    private static var sparkImages: [String: CGImage] = [:]

    static func palette(index: Int, dark: Bool) -> (core: UInt32, main: UInt32, trail: UInt32) {
        let core = dark ? NewYearPalette.fireworkCoreDarkRGB : NewYearPalette.fireworkCoreLightRGB
        let gold = dark ? NewYearPalette.fireworkGoldDarkRGB : NewYearPalette.fireworkGoldLightRGB
        let red = dark ? NewYearPalette.fireworkCrimsonDarkRGB : NewYearPalette.fireworkCrimsonLightRGB
        let cyan = dark ? NewYearPalette.fireworkCyanDarkRGB : NewYearPalette.fireworkCyanLightRGB
        let rose = dark ? NewYearPalette.fireworkRoseDarkRGB : NewYearPalette.fireworkRoseLightRGB
        switch index % 4 {
        case 0: return (core, gold, dark ? 0xFFAA52 : 0xD8961E)
        case 1: return (core, red, dark ? 0xFFD068 : 0xD8761A)
        case 2: return (core, cyan, dark ? 0xC8F0FF : 0x4A7ED4)
        default: return (core, rose, dark ? 0xFF8AA8 : 0xCC7622)
        }
    }

    static func sparkSprite(classic: Bool, dark: Bool, scale: CGFloat) -> CGImage? {
        let s = max(1, Int(scale.rounded()))
        let key = "\(classic)|\(dark)|\(s)"
        if let hit = sparkImages[key] { return hit }
        let format = UIGraphicsImageRendererFormat()
        format.scale = CGFloat(s)
        format.opaque = false
        format.preferredRange = .standard // explicit sRGB
        let img: CGImage?
        if classic {
            let side: CGFloat = 32.0
            img = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { ctx in
                let cg = ctx.cgContext
                let center = CGPoint(x: side * 0.5, y: side * 0.5)
                let radius = side * 0.44 // 12.5% transparent outer margin prevents CA edge clamping
                let colors: CFArray = dark
                    ? [
                        UIColor.white.withAlphaComponent(1.0).cgColor,
                        UIColor.white.withAlphaComponent(0.92).cgColor,
                        UIColor.white.withAlphaComponent(0.44).cgColor,
                        UIColor.white.withAlphaComponent(0.09).cgColor,
                        UIColor.white.withAlphaComponent(0.0).cgColor,
                      ] as CFArray
                    : [
                        UIColor.white.withAlphaComponent(1.0).cgColor,
                        UIColor.white.withAlphaComponent(0.96).cgColor,
                        UIColor.white.withAlphaComponent(0.62).cgColor,
                        UIColor.white.withAlphaComponent(0.14).cgColor,
                        UIColor.white.withAlphaComponent(0.0).cgColor,
                      ] as CFArray
                if let grad = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!, colors: colors, locations: [0.0, 0.24, 0.50, 0.80, 1.0]) {
                    cg.drawRadialGradient(grad, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [])
                }
            }.cgImage
        } else {
            let side: CGFloat = 12.0
            img = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { ctx in
                let cg = ctx.cgContext
                cg.setShouldAntialias(false)
                cg.setFillColor(UIColor.white.cgColor)
                cg.fill(CGRect(x: 3.0, y: 3.0, width: 6.0, height: 6.0))
            }.cgImage
        }
        if let img {
            if sparkImages.count >= 16 { sparkImages.removeAll(keepingCapacity: true) }
            sparkImages[key] = img
        }
        return img
    }
}

/// Process-wide continuous phase & rolling seed generator for newly created or rebuilt `CAEmitterLayer`s.
/// Keeps initial prewarm strictly bounded in `[minPrewarm, minPrewarm + phaseSpan)` so switching tabs or
/// pushing/popping routes picks up smoothly mid-show without fast-forwarding unbounded elapsed time on frame 1.
@MainActor
private enum NewYearFireworksClock {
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

private final class NewYearFireworksUIView: UIView {
    struct CorridorSpec {
        let xFraction: CGFloat
        let yFraction: CGFloat
        let paletteIndex: Int
        let phaseOffset: CFTimeInterval
        let seed: UInt32
    }

    private enum PlaybackState: Equatable {
        case uninitialized
        case running
        case paused
    }

    // Two flanking corridors tucked strictly between leading pill/back button, centered nav title, and trailing action button.
    // Four lightweight CAEmitterLayers (2 alternating palettes per corridor) share one sRGB sprite with zero CPU per frame.
    static let corridors: [CorridorSpec] = [
        CorridorSpec(xFraction: 0.265, yFraction: 0.41, paletteIndex: 0, phaseOffset: 0.00, seed: 202721),
        CorridorSpec(xFraction: 0.755, yFraction: 0.41, paletteIndex: 1, phaseOffset: 0.90, seed: 202722),
        CorridorSpec(xFraction: 0.265, yFraction: 0.41, paletteIndex: 2, phaseOffset: 1.80, seed: 202723),
        CorridorSpec(xFraction: 0.755, yFraction: 0.41, paletteIndex: 3, phaseOffset: 2.70, seed: 202724),
    ]

    static let staticBursts: [(xFraction: CGFloat, yFraction: CGFloat, scale: CGFloat, paletteIndex: Int, seed: UInt64)] = [
        (0.265, 0.42, 0.96, 0, 0x2027_1001),
        (0.755, 0.42, 0.92, 1, 0x2027_1002),
    ]

    static func baseRadius(for height: CGFloat) -> CGFloat {
        min(20.0, max(15.0, height * 0.19))
    }

    private let fadeMask = CAGradientLayer()
    private var emitterLayers: [CAEmitterLayer] = []
    private var classic = true
    private var dark = true
    private var externallyPaused = false
    private var playbackState: PlaybackState = .uninitialized
    private var lastCellsSignature = ""
    private var nowProvider: () -> CFTimeInterval = { CACurrentMediaTime() }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        clipsToBounds = true

        fadeMask.startPoint = CGPoint(x: 0.5, y: 0.0)
        fadeMask.endPoint = CGPoint(x: 0.5, y: 1.0)
        fadeMask.colors = [
            UIColor.white.withAlphaComponent(0.94).cgColor,
            UIColor.white.cgColor,
            UIColor.white.withAlphaComponent(0.92).cgColor,
            UIColor.white.withAlphaComponent(0.0).cgColor,
        ]
        fadeMask.locations = [0.0, 0.08, 0.70, 0.94]
        layer.mask = fadeMask

        for _ in Self.corridors {
            let em = CAEmitterLayer()
            em.emitterShape = .rectangle
            em.birthRate = 0
            em.speed = 0
            em.isHidden = true
            layer.addSublayer(em)
            emitterLayers.append(em)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(classic: Bool, dark: Bool, paused: Bool) {
        let changed = self.classic != classic || self.dark != dark
        self.classic = classic
        self.dark = dark
        self.externallyPaused = paused
        if changed { lastCellsSignature = "" }
        syncPresentation()
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            pauseEmitters(at: nowProvider())
            CATransaction.commit()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        syncPresentation()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fadeMask.frame = bounds
        CATransaction.commit()
        syncPresentation()
    }

    private func syncPresentation() {
        let now = nowProvider()
        let shouldRun = window != nil && !externallyPaused && bounds.width > 24 && bounds.height > 12

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        guard shouldRun else {
            pauseEmitters(at: now)
            return
        }

        updateEmitterGeometry()
        let rebuilt = rebuildCellsIfNeeded(now: now)
        startOrResumeEmitters(rebuilt: rebuilt, now: now)
    }

    private func updateEmitterGeometry() {
        let h = bounds.height
        let launchY = h * 0.78
        for (idx, spec) in Self.corridors.enumerated() {
            let em = emitterLayers[idx]
            em.frame = bounds
            em.emitterShape = .rectangle
            em.emitterPosition = CGPoint(x: bounds.width * spec.xFraction, y: launchY)
            em.emitterSize = CGSize(width: min(14.0, bounds.width * 0.036), height: 2.0)
        }
    }

    @discardableResult
    private func rebuildCellsIfNeeded(now: CFTimeInterval) -> Bool {
        guard bounds.width > 24, bounds.height > 12 else { return false }
        let scale = window?.screen.scale ?? traitCollection.displayScale
        let effectiveScale = CGFloat(max(1, Int((scale > 0 ? scale : 2.0).rounded())))
        let sig = "\(classic)|\(dark)|\(Int(bounds.height.rounded()))|\(Int(effectiveScale))"
        guard sig != lastCellsSignature || emitterLayers.first?.emitterCells == nil else { return false }
        lastCellsSignature = sig

        guard let sprite = NewYearFireworkSpriteCache.sparkSprite(classic: classic, dark: dark, scale: effectiveScale) else {
            return false
        }

        let h = bounds.height
        let flyLife: Float = 0.40
        let rocketVel = h * 1.22
        let rocketVelRange = h * 0.14
        // UIKit Y-down coordinates: UP is `-.pi / 2`, gravity (downward) is POSITIVE!
        let rocketGravity = h * 0.92
        let burstVel = min(46.0, max(34.0, h * 0.41))
        let burstGravity: CGFloat = 34.0
        let burstLife: Float = 1.15
        let rocketScale: CGFloat = classic ? 0.15 : 0.34
        let alphaFactor: CGFloat = dark ? 0.94 : 0.84

        for (idx, spec) in Self.corridors.enumerated() {
            let em = emitterLayers[idx]
            let pal = NewYearFireworkSpriteCache.palette(index: spec.paletteIndex, dark: dark)
            let phase = NewYearFireworksClock.initialPhase(
                now: now,
                minPrewarm: 1.9,
                channelOffset: spec.phaseOffset,
                baseSeed: spec.seed
            )

            em.renderMode = (dark && classic) ? .additive : .unordered
            em.seed = phase.seed

            // Level 1: Ascending rocket strictly within the corridor (fixed lifetime -> 100% apex detonation).
            let rocket = CAEmitterCell()
            rocket.name = "rocket"
            rocket.contents = sprite
            rocket.contentsScale = effectiveScale
            rocket.color = UIColor(rgb: dark ? 0xFFFFFF : pal.main).withAlphaComponent(alphaFactor).cgColor
            rocket.birthRate = 0.28
            rocket.lifetime = flyLife
            rocket.lifetimeRange = 0.0
            rocket.emissionLongitude = -.pi / 2.0
            rocket.emissionRange = 0.08
            rocket.velocity = rocketVel
            rocket.velocityRange = rocketVelRange
            rocket.yAcceleration = rocketGravity
            rocket.scale = rocketScale

            // Level 2a: Delicate downward-trailing comet tail behind rising rocket.
            let rocketTrail = CAEmitterCell()
            rocketTrail.name = "rocketTrail"
            rocketTrail.contents = sprite
            rocketTrail.contentsScale = effectiveScale
            rocketTrail.color = UIColor(rgb: pal.main).withAlphaComponent((dark ? 0.72 : 0.62) * alphaFactor).cgColor
            rocketTrail.birthRate = classic ? 92.0 : 48.0
            rocketTrail.lifetime = 0.22
            rocketTrail.lifetimeRange = 0.05
            rocketTrail.velocity = 6.0
            rocketTrail.emissionLongitude = .pi / 2.0
            rocketTrail.emissionRange = 0.20
            rocketTrail.yAcceleration = 14.0
            rocketTrail.scale = classic ? 0.85 : 0.72
            rocketTrail.scaleSpeed = classic ? -2.4 : -1.8
            rocketTrail.alphaSpeed = -3.1

            // Level 2b: Corridor-bounded 3D spherical burst (graceful ~26pt bloom -> zero overlap with title/buttons).
            let burst = CAEmitterCell()
            burst.name = "burst"
            burst.contents = sprite
            burst.contentsScale = effectiveScale
            burst.color = UIColor(rgb: pal.main).withAlphaComponent(alphaFactor).cgColor
            burst.redRange = 0.10
            burst.greenRange = 0.10
            burst.blueRange = 0.08
            burst.birthRate = classic ? 920.0 : 620.0
            burst.beginTime = Double(flyLife) - 0.04
            burst.duration = 0.04
            burst.lifetime = burstLife
            burst.lifetimeRange = 0.26
            burst.emissionRange = .pi * 2.0
            burst.velocity = burstVel
            burst.velocityRange = burstVel * 0.56
            burst.yAcceleration = burstGravity
            burst.scale = classic ? 1.00 : 0.78
            burst.scaleRange = classic ? 0.24 : 0.18
            burst.scaleSpeed = classic ? -0.44 : -0.28
            burst.alphaRange = 0.14
            burst.alphaSpeed = -(0.90 / burstLife)

            // Level 3: Silky curved luminous wake behind every flying spark.
            let sparkTrail = CAEmitterCell()
            sparkTrail.name = "sparkTrail"
            sparkTrail.contents = sprite
            sparkTrail.contentsScale = effectiveScale
            sparkTrail.color = UIColor(rgb: pal.trail).withAlphaComponent((dark ? 0.74 : 0.56) * alphaFactor).cgColor
            sparkTrail.birthRate = classic ? 95.0 : 42.0
            sparkTrail.lifetime = 0.28
            sparkTrail.lifetimeRange = 0.06
            sparkTrail.velocity = 2.0
            sparkTrail.yAcceleration = 8.0
            sparkTrail.scale = classic ? 0.64 : 0.66
            sparkTrail.scaleSpeed = classic ? -1.65 : -1.45
            sparkTrail.alphaSpeed = -2.75
            burst.emitterCells = [sparkTrail]

            if classic {
                let flash = CAEmitterCell()
                flash.name = "flash"
                flash.contents = sprite
                flash.contentsScale = effectiveScale
                flash.color = UIColor(rgb: dark ? 0xFFF5D8 : pal.main).withAlphaComponent((dark ? 0.20 : 0.08) * alphaFactor).cgColor
                flash.birthRate = 25.0
                flash.beginTime = Double(flyLife) - 0.04
                flash.duration = 0.04
                flash.lifetime = 0.26
                flash.velocity = 0.0
                flash.scale = 5.2
                flash.scaleSpeed = 3.0
                flash.alphaSpeed = -1.0
                rocket.emitterCells = [rocketTrail, flash, burst]
            } else {
                rocket.emitterCells = [rocketTrail, burst]
            }

            em.emitterCells = [rocket]
        }
        return true
    }

    /// QA1673 pause: freezes each emitter's local clock via `speed = 0` + `timeOffset` and hides the layer
    /// so app switches / backgrounding stop all GPU work while preserving exact mid-air particle positions for resume.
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
            for (idx, em) in emitterLayers.enumerated() {
                let spec = Self.corridors[idx]
                let phase = NewYearFireworksClock.initialPhase(
                    now: now,
                    minPrewarm: 1.9,
                    channelOffset: spec.phaseOffset,
                    baseSeed: spec.seed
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
}

private struct NewYearFireworksRepresentable: UIViewRepresentable {
    let classic: Bool
    let dark: Bool
    let paused: Bool

    func makeUIView(context: Context) -> NewYearFireworksUIView {
        let view = NewYearFireworksUIView()
        view.configure(classic: classic, dark: dark, paused: paused)
        return view
    }

    func updateUIView(_ uiView: NewYearFireworksUIView, context: Context) {
        uiView.configure(classic: classic, dark: dark, paused: paused)
    }
}

/// Aerial New Year fireworks band (pure GPU 3-level `CAEmitterLayer` physics particles when active; organic static
/// spark constellation under Reduce Motion, Low Power Mode, background, or `-uiDemo YES` snapshots).
struct NewYearFireworksLayer: View {
    var height: CGFloat = 108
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
        Group {
            if ChristmasPalette.isDemoSnapshot {
                staticCanvas
            } else {
                // Keep `NewYearFireworksRepresentable` alive across transient `scenePhase` / foreground pauses so
                // QA1673 resumes mid-air particles seamlessly instead of tearing down and rebuilding the UIView.
                ZStack {
                    if !animate {
                        staticCanvas
                    }
                    NewYearFireworksRepresentable(classic: look.isClassic, dark: scheme == .dark, paused: !animate)
                }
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
        let bursts = NewYearFireworksUIView.staticBursts
        return Canvas { context, size in
            guard size.width > 24, size.height > 12 else { return }
            let baseRadius = NewYearFireworksUIView.baseRadius(for: size.height)
            let alpha: CGFloat = dark ? 0.84 : 0.76
            for spec in bursts {
                let c = CGPoint(x: size.width * spec.xFraction, y: size.height * spec.yFraction)
                let pal = NewYearFireworkSpriteCache.palette(index: spec.paletteIndex, dark: dark)
                if classic {
                    drawStaticOrganicClassicBurst(&context, center: c, radius: baseRadius * spec.scale, dark: dark, palette: pal, alpha: alpha, seed: spec.seed)
                } else {
                    drawStaticOrganicPixelBurst(&context, center: c, radius: baseRadius * spec.scale, px: 2.0, palette: pal, alpha: alpha, seed: spec.seed)
                }
            }
            let gold = Color(uiColor: UIColor(rgb: dark ? NewYearPalette.fireworkGoldDarkRGB : NewYearPalette.fireworkGoldLightRGB))
            let stars: [(CGFloat, CGFloat, CGFloat)] = [(0.205, 0.24, 2.6), (0.325, 0.25, 2.4), (0.695, 0.25, 2.4), (0.825, 0.24, 2.6)]
            for (xf, yf, sr) in stars {
                let sx = size.width * xf, sy = size.height * yf
                if classic {
                    var p = Path()
                    p.move(to: CGPoint(x: sx, y: sy - sr))
                    p.addLine(to: CGPoint(x: sx + sr * 0.28, y: sy - sr * 0.28))
                    p.addLine(to: CGPoint(x: sx + sr, y: sy))
                    p.addLine(to: CGPoint(x: sx + sr * 0.28, y: sy + sr * 0.28))
                    p.addLine(to: CGPoint(x: sx, y: sy + sr))
                    p.addLine(to: CGPoint(x: sx - sr * 0.28, y: sy + sr * 0.28))
                    p.addLine(to: CGPoint(x: sx - sr, y: sy))
                    p.addLine(to: CGPoint(x: sx - sr * 0.28, y: sy - sr * 0.28))
                    p.closeSubpath()
                    context.fill(p, with: .color(gold.opacity(0.46)))
                } else {
                    let px: CGFloat = 1.5
                    let ox = sx.rounded(), oy = sy.rounded()
                    for (dx, dy) in [(0, -1), (-1, 0), (0, 0), (1, 0), (0, 1)] {
                        context.fill(Path(CGRect(x: ox + CGFloat(dx) * px, y: oy + CGFloat(dy) * px, width: px, height: px)),
                                     with: .color(gold.opacity(0.48)))
                    }
                }
            }
        }
    }

    private func drawStaticOrganicClassicBurst(
        _ context: inout GraphicsContext,
        center: CGPoint,
        radius r: CGFloat,
        dark: Bool,
        palette: (core: UInt32, main: UInt32, trail: UInt32),
        alpha: CGFloat,
        seed: UInt64
    ) {
        let coreColor = Color(uiColor: UIColor(rgb: palette.core))
        let mainColor = Color(uiColor: UIColor(rgb: palette.main))
        let trailColor = Color(uiColor: UIColor(rgb: palette.trail))

        let haloR = r * 0.72
        context.fill(
            Path(ellipseIn: CGRect(x: center.x - haloR, y: center.y - haloR, width: haloR * 2, height: haloR * 2)),
            with: .radialGradient(
                Gradient(colors: [coreColor.opacity((dark ? 0.28 : 0.14) * alpha), mainColor.opacity((dark ? 0.10 : 0.05) * alpha), mainColor.opacity(0)]),
                center: center,
                startRadius: 0,
                endRadius: haloR
            )
        )

        var state = seed ^ 0x9E37_79B9_7F4A_7C15
        func nextUnit() -> CGFloat {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return CGFloat((state >> 33) & 0x7FFF_FFFF) / CGFloat(0x7FFF_FFFF)
        }

        let count = 28
        for i in 0..<count {
            let ang = (Double(i) / Double(count)) * Double.pi * 2.0 + Double(nextUnit() - 0.5) * 0.36
            let z = nextUnit() * 2.0 - 1.0
            let sphereR = sqrt(max(0.0, 1.0 - z * z))
            let dist = r * (0.28 + 0.74 * sphereR * (0.82 + nextUnit() * 0.24))
            let dx = CGFloat(cos(ang)), dy = CGFloat(sin(ang))
            let droop = (dist / max(1, r)) * r * 0.20 * (0.75 + nextUnit() * 0.5)

            let head = CGPoint(x: center.x + dx * dist, y: center.y + dy * dist + droop)
            let tailFactor: CGFloat = 0.58 + nextUnit() * 0.16
            let tail = CGPoint(x: center.x + dx * dist * tailFactor, y: center.y + dy * dist * tailFactor + droop * 0.45)

            let sparkAlpha = alpha * (0.48 + 0.52 * sphereR)
            var seg = Path()
            seg.move(to: tail)
            seg.addLine(to: head)
            context.stroke(seg, with: .color(trailColor.opacity(sparkAlpha * (dark ? 0.54 : 0.46))),
                           style: StrokeStyle(lineWidth: max(0.8, r * 0.045), lineCap: .round))

            let dotR = max(0.9, r * (0.045 + 0.035 * nextUnit()))
            let dotCol = nextUnit() < 0.28 ? coreColor : mainColor
            context.fill(Path(ellipseIn: CGRect(x: head.x - dotR, y: head.y - dotR, width: dotR * 2, height: dotR * 2)),
                         with: .color(dotCol.opacity(sparkAlpha)))
        }
    }

    private func drawStaticOrganicPixelBurst(
        _ context: inout GraphicsContext,
        center: CGPoint,
        radius r: CGFloat,
        px: CGFloat,
        palette: (core: UInt32, main: UInt32, trail: UInt32),
        alpha: CGFloat,
        seed: UInt64
    ) {
        let coreColor = Color(uiColor: UIColor(rgb: palette.core))
        let mainColor = Color(uiColor: UIColor(rgb: palette.main))
        let trailColor = Color(uiColor: UIColor(rgb: palette.trail))
        var state = seed ^ 0xA24B_AED4_963E_E407
        func nextUnit() -> CGFloat {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return CGFloat((state >> 33) & 0x7FFF_FFFF) / CGFloat(0x7FFF_FFFF)
        }
        func put(_ pt: CGPoint, _ col: Color, _ a: CGFloat) {
            let sx = (pt.x / px).rounded() * px
            let sy = (pt.y / px).rounded() * px
            context.fill(Path(CGRect(x: sx, y: sy, width: px, height: px)), with: .color(col.opacity(a)))
        }
        put(center, coreColor, alpha * 0.92)
        let count = 20
        for i in 0..<count {
            let ang = (Double(i) / Double(count)) * Double.pi * 2.0 + Double(nextUnit() - 0.5) * 0.35
            let z = nextUnit() * 2.0 - 1.0
            let sphereR = sqrt(max(0.0, 1.0 - z * z))
            let dist = r * (0.28 + 0.72 * sphereR)
            let dx = CGFloat(cos(ang)), dy = CGFloat(sin(ang))
            let droop = (dist / max(1, r)) * r * 0.16
            let head = CGPoint(x: center.x + dx * dist, y: center.y + dy * dist + droop)
            let mid = CGPoint(x: center.x + dx * dist * 0.72, y: center.y + dy * dist * 0.72 + droop * 0.55)
            let sa = alpha * (0.50 + 0.48 * sphereR)
            put(mid, trailColor, sa * 0.52)
            put(head, nextUnit() < 0.25 ? coreColor : mainColor, sa)
        }
    }
}

/// Thin seasonal cap resting along the top inner edge of Classic cards & compose boxes:
/// - Christmas: organic snowdrift mounds
/// - New Year's Day: subtle champagne-gold hairline sheen + delicate corner 4-point sparkle
struct ChristmasSnowdriftCap: View {
    var compact = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.activeHoliday) private var activeHoliday

    var body: some View {
        if activeHoliday.isNewYear {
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
        let base: CGFloat = compact ? 3.0 : 4.2
        let crestHigh: CGFloat = compact ? 1.4 : 2.0
        let crestLow: CGFloat = compact ? 0.7 : 1.0
        let capHeight: CGFloat = compact ? 6.0 : 8.5
        return Canvas { context, size in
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
    /// Adds a subtle seasonal cap along the top inner edge of a rounded container when a holiday theme is active.
    func christmasSnowdrift(radius: CGFloat, compact: Bool = false) -> some View {
        modifier(ChristmasSnowdriftModifier(radius: radius, compact: compact))
    }

    /// Adds the delicate garland strip cleanly along the top edge under the navigation bar when a holiday theme is active.
    func christmasTopAtmosphere(lights: Bool = true) -> some View {
        modifier(ChristmasTopAtmosphereModifier(lights: lights))
    }
}

/// Full-page background: `Theme.base`, optional Pixel `Scanlines`, and (when a seasonal holiday is active)
/// optional seasonal sky wash (skipped in `decorationsOnly` mode so custom palettes stay clean) + GPU snowfall/fireworks.
struct ChristmasPageBackground: View {
    var scanlines = true
    var fireworks = true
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
                if activeHoliday.isNewYear {
                    if fireworks {
                        NewYearFireworksLayer(height: 108)
                            .padding(.top, 42)
                    }
                } else {
                    ChristmasSnowflakesLayer(height: 150, density: 26)
                        .padding(.top, 56)
                }
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Top-leading toolbar badge for active holiday theme, hiding the redundant iOS 26+ glass bubble so there is no double-pill.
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

/// Compact non-intrusive top bar holiday badge (`❄ Xmas` / `✨ 2027` in Classic; `* XMAS *` / `* 2027 *` in Pixel).
struct ChristmasBarPill: View {
    @Environment(\.interfaceLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.activeHoliday) private var activeHoliday
    @Environment(\.paletteSignature) private var paletteSignature

    var body: some View {
        let _ = paletteSignature
        let isNewYear = activeHoliday.isNewYear
        let yearLabel = String(HolidayTheme.newYearDisplayYear())
        if look.isClassic {
            HStack(spacing: 4) {
                Image(systemName: isNewYear ? "sparkles" : "snowflake")
                    .font(.system(size: 10, weight: .semibold))
                Text(isNewYear ? yearLabel : "Xmas")
                    .font(.system(size: 11, weight: .semibold))
            }
            .foregroundStyle(Theme.signal)
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(Capsule().fill(Theme.signal.opacity(scheme == .dark ? 0.18 : 0.10)))
            .overlay(Capsule().strokeBorder(Theme.signal.opacity(scheme == .dark ? 0.34 : 0.24), lineWidth: 0.6))
            .fixedSize()
            .allowsHitTesting(false)
            .accessibilityLabel(isNewYear ? "New Year's Day \(yearLabel)" : "Merry Christmas")
        } else {
            Text(isNewYear ? "* \(yearLabel) *" : "* XMAS *")
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(Theme.signal)
                .padding(.horizontal, 6)
                .frame(height: 20)
                .background(Theme.raised)
                .overlay(Rectangle().strokeBorder(Theme.signal.opacity(0.60), lineWidth: 1))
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
    @Environment(\.activeHoliday) private var activeHoliday
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if activeHoliday.isNewYear {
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

            // 1. Main 4-point concave champagne sparkle seated cleanly on upper-left arc (-130 deg).
            let a1 = -130.0 * CGFloat.pi / 180.0
            let s1 = CGPoint(x: cx + cos(a1) * R * 0.96, y: cy + sin(a1) * R * 0.96)
            let r1 = R * 0.44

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
        .offset(y: -side * 0.30)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private static let newYearPixelStarRows: [String] = [
        "..H.....",
        ".HGH..H.",
        "HGWGH.G.",
        ".HGH....",
        "..D.....",
    ]

    private var newYearPixelStar: some View {
        let dark = scheme == .dark
        let px: CGFloat = side >= 48 ? 3.5 : (side >= 28 ? 2.0 : (side >= 22 ? 1.75 : 1.5))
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
