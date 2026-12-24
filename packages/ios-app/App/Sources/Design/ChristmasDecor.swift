import AgentSwitchKit
import SwiftUI
import UIKit

// Real frontend Christmas visual decorations for iOS (Classic + Pixel, Light + Dark):
// - Winter sky wash + crisp snowflakes (especially vivid in Light mode)
// - Delicate fairy lights strip below the navigation bar
// - Organic snowdrift caps on Classic cards & compose boxes
// - Compact top bar holiday badge (`❄ Christmas` / `* XMAS *`)
// - Santa hats for every RoomFaceView member (Classic vector + Pixel 12×8 sprite)
//
// All decorative layers are strictly `allowsHitTesting(false)`, never touch raw terminal panes,
// and freeze cleanly under Reduce Motion, background scenePhase, or `-uiDemo YES`.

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
    static let wireLight = Color(uiColor: UIColor(rgb: 0x3B526B))
    static let wireDark = Color(uiColor: UIColor(rgb: 0xA8C0B4))
    static let bulbsLight: [Color] = [
        Color(uiColor: UIColor(rgb: 0xC82834)),
        Color(uiColor: UIColor(rgb: 0xD98A00)),
        Color(uiColor: UIColor(rgb: 0x1E874B)),
        Color(uiColor: UIColor(rgb: 0x5A8EC4)),
    ]
    static let bulbsDark: [Color] = [
        Color(uiColor: UIColor(rgb: 0xE5484D)),
        Color(uiColor: UIColor(rgb: 0xF5B942)),
        Color(uiColor: UIColor(rgb: 0x34C77B)),
        Color(uiColor: UIColor(rgb: 0xE8F3FF)),
    ]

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

/// Crisp snowflakes layer (6-pointed vector flakes + snow dots in Classic; 5×5 & 2×2 pixel sprites in Pixel).
/// In Light mode, snowflakes combine a frosted sky-blue outline/shadow with pure white crystal strokes plus
/// frosted ice-blue particles so they stand out cleanly against bright winter backgrounds.
struct ChristmasSnowflakesLayer: View {
    var height: CGFloat = 82
    var density: Int = 20
    @Environment(\.interfaceLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    private struct Flake {
        let xJitter: Double
        let y: Double
        let size: Double
        let speed: Double
        let sway: Double
        let phase: Double
        let isCrystal: Bool
        let isFrosted: Bool
        let opacity: Double
    }

    private static let flakes: [Flake] = {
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
            let speed = 0.045 + next() * 0.055
            let sway = 3.0 + next() * 6.0
            let phase = next() * Double.pi * 2
            let isFrosted = !isCrystal && (i % 2 == 1)
            let opacity = isCrystal ? (0.26 + next() * 0.14) : (0.18 + next() * 0.14)
            return Flake(xJitter: xJitter, y: y, size: size, speed: speed, sway: sway, phase: phase,
                         isCrystal: isCrystal, isFrosted: isFrosted, opacity: opacity)
        }
    }()

    private var animate: Bool { !ChristmasPalette.isDemoSnapshot && !reduceMotion && scenePhase == .active }

    var body: some View {
        Group {
            if animate {
                TimelineView(.animation(minimumInterval: 1.0 / 20)) { context in
                    canvas(elapsed: context.date.timeIntervalSinceReferenceDate)
                }
            } else {
                canvas(elapsed: 0)
            }
        }
        .frame(height: height)
        .frame(maxWidth: .infinity)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func canvas(elapsed: TimeInterval) -> some View {
        let dark = scheme == .dark
        let classic = look.isClassic
        let count = min(density, Self.flakes.count)
        return Canvas { context, size in
            guard size.width > 1, size.height > 1, count > 0 else { return }
            for i in 0..<count {
                let f = Self.flakes[i]
                let slot = (Double(i) + 0.15 + f.xJitter * 0.70) / Double(count)
                let ny = elapsed == 0
                    ? f.y
                    : (f.y + elapsed * f.speed).truncatingRemainder(dividingBy: 1.0)
                let sway = elapsed == 0 ? 0 : sin(elapsed * 0.9 + f.phase) * f.sway
                let cx = slot * size.width + sway
                let cy = ny * size.height
                let edgeFade = min(1.0, max(0.0, (1.0 - ny) / 0.24)) * min(1.0, max(0.35, ny / 0.10))
                guard edgeFade > 0.02 else { continue }

                if classic {
                    drawClassicFlake(&context, flake: f, center: CGPoint(x: cx, y: cy), dark: dark, fade: edgeFade, angle: elapsed * 0.25 + f.phase)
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
                (2, 0),
                (1, 1), (2, 1), (3, 1),
                (0, 2), (1, 2), (2, 2), (3, 2), (4, 2),
                (1, 3), (2, 3), (3, 3),
                (2, 4),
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

/// Delicate fairy lights strip directly under navigation bars (Classic: 14pt curved wire + bulbs; Pixel: 8pt 4×4 pixel dots).
struct ChristmasFairyLightsStrip: View {
    @Environment(\.interfaceLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    private var animate: Bool { !ChristmasPalette.isDemoSnapshot && !reduceMotion && scenePhase == .active }

    var body: some View {
        Group {
            if animate {
                TimelineView(.animation(minimumInterval: 1.0 / 12)) { context in
                    strip(elapsed: context.date.timeIntervalSinceReferenceDate)
                }
            } else {
                strip(elapsed: 0)
            }
        }
        .frame(height: look.isClassic ? 14 : 8)
        .frame(maxWidth: .infinity)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func strip(elapsed: TimeInterval) -> some View {
        let classic = look.isClassic
        let dark = scheme == .dark
        let bulbs = dark ? ChristmasPalette.bulbsDark : ChristmasPalette.bulbsLight
        return Canvas { context, size in
            guard size.width > 12 else { return }
            if classic {
                let wireColor = (dark ? ChristmasPalette.wireDark : ChristmasPalette.wireLight).opacity(dark ? 0.24 : 0.22)
                let span: CGFloat = 68
                var wire = Path()
                wire.move(to: CGPoint(x: 0, y: 1.5))
                var x: CGFloat = 0
                while x < size.width {
                    let next = min(x + span, size.width)
                    let mid = (x + next) * 0.5
                    let dip: CGFloat = 5.5 * ((next - x) / span)
                    wire.addQuadCurve(to: CGPoint(x: next, y: 1.5), control: CGPoint(x: mid, y: 1.5 + dip))
                    x = next
                }
                context.stroke(wire, with: .color(wireColor), style: StrokeStyle(lineWidth: 0.9, lineCap: .round))

                let spacing: CGFloat = 34
                var bx: CGFloat = 18
                var idx = 0
                while bx < size.width - 12 {
                    let t = (bx.truncatingRemainder(dividingBy: span)) / span
                    let wireY = 1.5 + 2 * (1 - t) * t * 5.5
                    let bulbColor = bulbs[idx % bulbs.count]
                    let twinkle = elapsed == 0 ? 1.0 : (0.76 + 0.24 * sin(elapsed * 2.1 + Double(idx) * 1.15))

                    let haloRect = CGRect(x: bx - 5.5, y: wireY + 0.5, width: 11, height: 11)
                    context.fill(Path(ellipseIn: haloRect),
                                 with: .color(bulbColor.opacity((dark ? 0.34 : 0.18) * twinkle)))
                    let cap = CGRect(x: bx - 1.2, y: wireY - 0.3, width: 2.4, height: 2.0)
                    context.fill(Path(cap), with: .color(wireColor.opacity(2.2)))
                    let bulbRect = CGRect(x: bx - 2.3, y: wireY + 1.5, width: 4.6, height: 6.2)
                    context.fill(Path(ellipseIn: bulbRect), with: .color(bulbColor.opacity(0.95 * twinkle)))
                    let glint = CGRect(x: bx - 0.9, y: wireY + 2.6, width: 1.3, height: 1.6)
                    context.fill(Path(ellipseIn: glint), with: .color(ChristmasPalette.snowWhite.opacity(dark ? 0.65 : 0.72)))

                    bx += spacing
                    idx += 1
                }
            } else {
                let wireRect = CGRect(x: 0, y: 1, width: size.width, height: 1)
                context.fill(Path(wireRect), with: .color(Theme.line.opacity(dark ? 0.75 : 0.85)))

                let spacing: CGFloat = 26
                var bx: CGFloat = 13
                var idx = 0
                while bx < size.width - 10 {
                    let x = bx.rounded()
                    let bulbColor = bulbs[idx % bulbs.count]
                    let twinkle = elapsed == 0 ? 1.0 : (0.72 + 0.28 * sin(elapsed * 2.3 + Double(idx) * 1.3))
                    if dark {
                        let glow = CGRect(x: x - 3, y: 2, width: 6, height: 6)
                        context.fill(Path(glow), with: .color(bulbColor.opacity(0.26 * twinkle)))
                    }
                    context.fill(Path(CGRect(x: x - 1, y: 2, width: 2, height: 1)), with: .color(Theme.secondaryInk.opacity(0.55)))
                    context.fill(Path(CGRect(x: x - 2, y: 3, width: 4, height: 4)), with: .color(bulbColor.opacity(0.96 * twinkle)))
                    context.fill(Path(CGRect(x: x - 1, y: 3, width: 1, height: 1)), with: .color(ChristmasPalette.snowWhite.opacity(0.65)))
                    bx += spacing
                    idx += 1
                }
            }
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
    /// Adds a subtle Classic snowdrift cap along the top inner edge of a rounded container when Christmas theme is active.
    func christmasSnowdrift(radius: CGFloat, compact: Bool = false) -> some View {
        modifier(ChristmasSnowdriftModifier(radius: radius, compact: compact))
    }

    /// Adds the delicate fairy lights strip cleanly along the top edge under the navigation bar when Christmas theme is active.
    func christmasTopAtmosphere(lights: Bool = true) -> some View {
        modifier(ChristmasTopAtmosphereModifier(lights: lights))
    }
}

/// Full-page background: `Theme.base`, optional Pixel `Scanlines`, and (when `AppTheme.christmas` is active) a crisp
/// winter sky gradient + drifting snowflakes extending behind the navigation bar so text & cards stay 100% legible.
struct ChristmasPageBackground: View {
    var scanlines = true
    @Environment(\.interfaceLook) private var look
    @Environment(\.appTheme) private var appTheme

    var body: some View {
        ZStack(alignment: .top) {
            Theme.base
            if scanlines, !look.isClassic { Scanlines() }
            if appTheme.isChristmas {
                ChristmasWinterSky(height: 200)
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
    @Environment(\.appTheme) private var appTheme

    func body(content: Content) -> some View {
        content.overlay(alignment: .top) {
            if look.isClassic, appTheme.isChristmas {
                ChristmasSnowdriftCap(compact: compact)
                    .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
                    .allowsHitTesting(false)
            }
        }
    }
}

private struct ChristmasTopAtmosphereModifier: ViewModifier {
    let lights: Bool
    @Environment(\.appTheme) private var appTheme

    func body(content: Content) -> some View {
        content.overlay(alignment: .top) {
            if appTheme.isChristmas, lights {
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

    var body: some View {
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

            // Soft shadow under the fur brim where it rests on the avatar crown.
            var shadow = Path()
            shadow.move(to: CGPoint(x: W * 0.22, y: H * 0.78))
            shadow.addQuadCurve(to: CGPoint(x: W * 0.87, y: H * 0.80), control: CGPoint(x: W * 0.56, y: H * 0.66))
            shadow.addQuadCurve(to: CGPoint(x: W * 0.22, y: H * 0.78), control: CGPoint(x: W * 0.55, y: H * 0.94))
            context.fill(shadow, with: .color(Color.black.opacity(0.18)))

            // Red cone curving up and drooping down to the left (leaving top-right clear for `↺`).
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
