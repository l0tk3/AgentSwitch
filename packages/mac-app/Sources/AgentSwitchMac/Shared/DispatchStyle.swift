import AgentSwitchMacCore
import AppKit
import SwiftUI

// The Dispatch page's look (docs/ui-v0.md §7, demo `mac-window.html`): the inks of §7.3, square 1 px frames, `[ Word ]`
// buttons that invert under the pointer (the primary one turns signal), floating boxes with a dithered hard shadow, the
// progress blocks and the agents' sprites. Text people read stays in the system font.
//
// In the classic look (§8, `\.interfaceLook`) the same parts are a standard app's: the system's greys, buttons with
// round corners (the primary one filled with the accent), cards with a soft shadow, a thin progress bar.

/// The page's colours, dark / light (ui-v0 §7.3; resolved via `PaletteColorTokens` with zero `UserDefaults` I/O on draw).
enum Look {
    static var ground: Color { PaletteColorTokens.shared.current.ground }
    static var ink: Color { PaletteColorTokens.shared.current.ink }
    static var ink2: Color { PaletteColorTokens.shared.current.ink2 }
    static var faint: Color { PaletteColorTokens.shared.current.inkDim }
    static var line: Color { PaletteColorTokens.shared.current.line }
    /// A card's ground.
    static var panel: Color { PaletteColorTokens.shared.current.panel }
    /// What you said: a raised box (the signal colour is not for text backgrounds).
    static var raised: Color { PaletteColorTokens.shared.current.raised }
    static var hover: Color { PaletteColorTokens.shared.current.hover }
    /// What you said, as its ground: the raised box of the pixel look; in the classic look a wash of the ink under
    /// ink text — as both agents' own desktop apps set a user's message.
    static var said: Color { PaletteColorTokens.shared.current.said }

    /// The highest thinking level's own colour (docs/terminal-v0.md §1 “滑块”, 2026-10-07): violet, and the deeper blue
    /// its line begins in. Nothing else is this colour.
    static var top: Color { PaletteColorTokens.shared.current.top }
    static var topDeep: Color { PaletteColorTokens.shared.current.topDeep }

    /// How an answer is set in this look — its size, the room between its lines and between its blocks (docs/ui-v0.md
    /// §8 “对话的字号”): the classic look sets what the agent says at 13, with a little more room between lines and
    /// blocks than a label has, so that it reads as text to read. It was 15, then 14 (the size both agents' own apps
    /// set prose); with the size his to set, the user tried them and chose 13 (2026-10-07: 经过我的测试 13pt的字体正合适，
    /// 作为默认字体吧). The pixel look keeps its own.
    static func prose(_ look: InterfaceLook) -> (size: CGFloat, lineSpacing: CGFloat, blockSpacing: CGFloat) {
        let own: (size: CGFloat, lineSpacing: CGFloat, blockSpacing: CGFloat) = look.isClassic ? (13, 5, 10) : (13.5, 4, 8)
        return (scaled(own.size), own.lineSpacing, own.blockSpacing)
    }

    /// The size an answer is set at in this look before the setting moves it: what the setting names a step by.
    static func proseBase(_ look: InterfaceLook) -> CGFloat { look.isClassic ? 13 : 13.5 }

    /// The size of what you type and of what you said, in the look in force: an answer's in the classic look, 14 in
    /// the pixel one.
    static var typed: CGFloat { scaled(InterfaceLook.current.isClassic ? 13 : 14) }

    /// A size of the conversation's text moved by the step set in 设置 › General (`TextSize`).
    static func scaled(_ size: CGFloat) -> CGFloat { CGFloat(TextSize.size(Double(size), step: TextScale.shared.step)) }

    /// A size of the conversation's text in this look (docs/ui-v0.md §8 “对话的字号”, 2026-10-07): the pixel look's own,
    /// set in its fixed-width letters; in the classic look three sizes — text 13, the steps and what is beside them
    /// 12, code and the small words 11 — a point under what both agents' own desktop apps set, as the user chose.
    static func size(_ pixel: CGFloat, _ look: InterfaceLook) -> CGFloat {
        guard look.isClassic else { return scaled(pixel) }
        switch pixel {
        case ..<11.75: return scaled(11)
        case ..<12.75: return scaled(12)
        case ..<13.75: return scaled(13)
        default: return scaled(pixel - 1)
        }
    }
    /// Code's ground (2026-10-03): a wash of ink, so a block or a span stands out on the page, a card and your raised
    /// box alike.
    static var code: Color { PaletteColorTokens.shared.current.code }

    /// The reading column (docs/dispatch-v0.md §2): at most 760 pt with its 24 pt sides.
    static let column: CGFloat = 760
    static let side: CGFloat = 24

    /// The classic look's layers (§8.1, 2026-11-26; user #428: 加一些圆角和层级, #450 chose "C"): the window's ground
    /// is the content's — the terminal's own on Terminals, so the two stay of one piece (2026-10-04: classic不够黑，
    /// 不够一体化，和终端有些割裂) —, with the bar, the rail and the status bar drawn on it and no lines between; a side
    /// column (a page's list, Files, a room's members) is a card a step lighter that floats over it with round
    /// corners (`sideCard`). `sidebar` is such a card's ground; `chrome` what the put-away rail comes out on.
    static var chrome: Color { PaletteColorTokens.shared.current.chrome }
    static var sidebar: Color { PaletteColorTokens.shared.current.chrome }
    /// The pixel look's side columns (docs/ui-v0.md §9.2): a deck a clear step off the window's ground; in the classic look the card's ground.
    static var deck: Color { PaletteColorTokens.shared.current.deck }
    /// The faint ring around a floating card.
    static var ring: Color { PaletteColorTokens.shared.current.ring }

    /// The classic look's corners (§8.1): a control's or a row's, a card's or a floating box's, a bubble's or the
    /// input's, the content panel's.
    static let controlRadius: CGFloat = 8
    static let cardRadius: CGFloat = 12
    static let bubbleRadius: CGFloat = 16
    /// What you said: a box with round corners.
    static let saidRadius: CGFloat = 12
    static let panelRadius: CGFloat = 12
    /// The room between the content panel and the window's edge, and between two panels.
    static let panelGap: CGFloat = 8
}

/// Named colour tokens for Christmas decorative accents (kept here so views hold zero raw hex literals).
enum ChristmasPalette {
    static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

    /// Explicit sRGB `CGColor` for Core Graphics / Core Animation decorative bitmaps (avoids HDR ColorSync lookups).
    static func cg(_ hex: UInt32, alpha: CGFloat = 1) -> CGColor {
        let r = CGFloat((hex >> 16) & 0xFF) / 255
        let g = CGFloat((hex >> 8) & 0xFF) / 255
        let b = CGFloat(hex & 0xFF) / 255
        return CGColor(colorSpace: sRGB, components: [r, g, b, alpha])!
    }

    // Winter sky wash
    static let skyTopLight = Color(nsColor: .rgb(0xD2E3F4))
    static let skyMidLight = Color(nsColor: .rgb(0xE6F0FA))
    static let skyTopDark = Color(nsColor: .rgb(0x162A20))
    static let skyMidDark = Color(nsColor: .rgb(0x0F1E17))

    // Snowflakes (hex + SwiftUI Color)
    static let snowWhiteHex: UInt32 = 0xFFFFFF
    static let snowOutlineLightHex: UInt32 = 0x8FB0D0
    static let snowFrostLightHex: UInt32 = 0x7BA3CB
    static let snowMintDarkHex: UInt32 = 0xDDF4EA
    static let snowWhite = Color.white
    static let snowOutlineLight = Color(nsColor: .rgb(snowOutlineLightHex))
    static let snowFrostLight = Color(nsColor: .rgb(snowFrostLightHex))
    static let snowMintDark = Color(nsColor: .rgb(snowMintDarkHex))

    // Fairy lights (hex + SwiftUI Color)
    static let wireLightHex: UInt32 = 0x3B526B
    static let wireDarkHex: UInt32 = 0xA8C0B4
    static let pixelWireLightHex: UInt32 = 0xC7D4E3
    static let pixelWireDarkHex: UInt32 = 0x24352B
    static let pixelSocketLightHex: UInt32 = 0x485564
    static let pixelSocketDarkHex: UInt32 = 0xA0B2A6
    static let bulbsLightHex: [UInt32] = [0xC82834, 0xD98A00, 0x1E874B, 0x5A8EC4]
    static let bulbsDarkHex: [UInt32] = [0xE5484D, 0xF5B942, 0x34C77B, 0xE8F3FF]
    static let wireLight = Color(nsColor: .rgb(wireLightHex))
    static let wireDark = Color(nsColor: .rgb(wireDarkHex))
    static let bulbsLight: [Color] = bulbsLightHex.map { Color(nsColor: .rgb($0)) }
    static let bulbsDark: [Color] = bulbsDarkHex.map { Color(nsColor: .rgb($0)) }

    // Snowdrift caps
    static let driftLight = Color.white
    static let driftShadowLight = Color(nsColor: .rgb(0x8EB0D2))
    static let driftDark = Color(nsColor: .rgb(0xEEF6F2))

    // Santa hats (Classic vector & Pixel 12×8 sprite)
    static let hatRedLight = Color(nsColor: .rgb(0xEE3E4B))
    static let hatRedDark = Color(nsColor: .rgb(0xB81724))
    static let hatHighlight = Color(nsColor: .rgb(0xFF8B94))
    static let hatFur = Color(nsColor: .rgb(0xFAF8F2))
    static let hatFurShade = Color(nsColor: .rgb(0xD9D4C8))
    static let pixelHatRed = Color(nsColor: .rgb(0xF03E4B))
    static let pixelHatDark = Color(nsColor: .rgb(0xB31926))
    static let pixelHatFur = Color(nsColor: .rgb(0xFAF8F2))
    static let pixelHatShade = Color(nsColor: .rgb(0xDBD5C7))
}

/// Named colour tokens for New Year's Day decorative accents (Dark: Midnight Champagne; Light L1: Morning Frost & Gold).
enum NewYearPalette {
    static func cg(_ hex: UInt32, alpha: CGFloat = 1) -> CGColor {
        ChristmasPalette.cg(hex, alpha: alpha)
    }

    // Midnight / Morning Frost sky wash (zero yellow tint in Light L1)
    static let skyTopLight = Color(nsColor: .rgb(0xD9E4F5))
    static let skyMidLight = Color(nsColor: .rgb(0xECF1FA))
    static let skyTopDark = Color(nsColor: .rgb(0x162242))
    static let skyMidDark = Color(nsColor: .rgb(0x0E152B))

    // Aerial fireworks & starlight bursts (sRGB hex)
    static let fireworkCoreDarkHex: UInt32 = 0xFFFBE6
    static let fireworkGoldDarkHex: UInt32 = 0xFFD257
    static let fireworkCrimsonDarkHex: UInt32 = 0xFF6478
    static let fireworkCyanDarkHex: UInt32 = 0x6BE0FF
    static let fireworkRoseDarkHex: UInt32 = 0xFFB067
    static let fireworkCoreLightHex: UInt32 = 0xFFFDF2
    static let fireworkGoldLightHex: UInt32 = 0xC8820E
    static let fireworkCrimsonLightHex: UInt32 = 0xD43648
    static let fireworkCyanLightHex: UInt32 = 0x2456B0
    static let fireworkRoseLightHex: UInt32 = 0xB8528C

    // Champagne garland charms (hex + SwiftUI Color)
    static let wireLightHex: UInt32 = 0xB89342
    static let wireDarkHex: UInt32 = 0xD4AF5A
    static let pixelWireLightHex: UInt32 = 0xCCD7E8
    static let pixelWireDarkHex: UInt32 = 0x334266
    static let charmsLightHex: [UInt32] = [0xC68A1C, 0xC93545, 0x24468E, 0xD49B24]
    static let charmsDarkHex: [UInt32] = [0xF5C451, 0xFFF5D8, 0xFF5A6E, 0x6AD8FF]
    static let charmsLight: [Color] = charmsLightHex.map { Color(nsColor: .rgb($0)) }
    static let charmsDark: [Color] = charmsDarkHex.map { Color(nsColor: .rgb($0)) }

    // Subtle card gold hairline cap
    static let capGoldLight = Color(nsColor: .rgb(0xC68A1C))
    static let capGoldDark = Color(nsColor: .rgb(0xF5C451))
    static let capSparkDark = Color(nsColor: .rgb(0xFFF6DC))

    // S1 Avatar Sparkle Hairpin Duo (Classic & Pixel 8×5)
    static let starHalo = Color(nsColor: .rgb(0xF8CE56))
    static let starShadow = Color(nsColor: .rgb(0x140E04))
    static let starTopDark = Color(nsColor: .rgb(0xFFF8D6))
    static let starMidDark = Color(nsColor: .rgb(0xF5C64C))
    static let starBotDark = Color(nsColor: .rgb(0xCE921E))
    static let starTopLight = Color(nsColor: .rgb(0xFFE88A))
    static let starMidLight = Color(nsColor: .rgb(0xE8AE2A))
    static let starBotLight = Color(nsColor: .rgb(0xBC7E12))
    static let starCompTop = Color(nsColor: .rgb(0xFFFAE0))
    static let starCompMid = Color(nsColor: .rgb(0xF4C452))
    static let starCompBot = Color(nsColor: .rgb(0xC88E20))
    static let starCore = Color(nsColor: .rgb(0xFFFDF0))
    static let starDotDark = Color(nsColor: .rgb(0xFFECA8))
    static let starDotLight = Color(nsColor: .rgb(0xD6981C))
    static let pixelStarW = Color(nsColor: .rgb(0xFFFDF0))
    static let pixelStarHDark = Color(nsColor: .rgb(0xFFE999))
    static let pixelStarHLight = Color(nsColor: .rgb(0xFFE07A))
    static let pixelStarGDark = Color(nsColor: .rgb(0xF5C451))
    static let pixelStarGLight = Color(nsColor: .rgb(0xE5AC2E))
    static let pixelStarDDark = Color(nsColor: .rgb(0xC98D1E))
    static let pixelStarDLight = Color(nsColor: .rgb(0xB57A10))
}

/// Pure sRGB bridge for palette swatches & the Custom Palette Editor (kept in DispatchStyle so views hold zero raw hex literals).
extension PaletteColor {
    var swiftUIColor: Color { Color(nsColor: .rgb(hex)) }

    static func from(_ color: Color) -> PaletteColor? {
        guard let srgb = NSColor(color).usingColorSpace(.sRGB) else { return nil }
        return PaletteColor(r: Double(srgb.redComponent), g: Double(srgb.greenComponent), b: Double(srgb.blueComponent))
    }
}

/// Curated swatches & gradient tokens for the Custom Palette Editor and Appearance settings.
enum PaletteEditorTokens {
    static let quickAccentsLight: [PaletteColor] = [
        PaletteColor(0x007AFF), PaletteColor(0x1D6CE0), PaletteColor(0xC82834), PaletteColor(0x1E824C),
        PaletteColor(0x6D4AFF), PaletteColor(0xC2562A), PaletteColor(0x0E8A98), PaletteColor(0xC82874),
    ]
    static let quickAccentsDark: [PaletteColor] = [
        PaletteColor(0x4EA4F6), PaletteColor(0x76C4E8), PaletteColor(0x34C77B), PaletteColor(0xE5484D),
        PaletteColor(0x8E70FF), PaletteColor(0xE8964A), PaletteColor(0x2EC4B6), PaletteColor(0xFF4D94),
    ]
    static let rainbowColors: [Color] = [
        PaletteColor(0xFF3B30).swiftUIColor,
        PaletteColor(0xFF9500).swiftUIColor,
        PaletteColor(0xFFCC00).swiftUIColor,
        PaletteColor(0x34C759).swiftUIColor,
        PaletteColor(0x00C7BE).swiftUIColor,
        PaletteColor(0x007AFF).swiftUIColor,
        PaletteColor(0x5856D6).swiftUIColor,
        PaletteColor(0xFF2D55).swiftUIColor,
        PaletteColor(0xFF3B30).swiftUIColor,
    ]
    static let customSwatchGradient: [Color] = [
        PaletteColor(0xFF5A5F).swiftUIColor,
        PaletteColor(0xFFB400).swiftUIColor,
        PaletteColor(0x34C77B).swiftUIColor,
        PaletteColor(0x4EA4F6).swiftUIColor,
        PaletteColor(0x8E70FF).swiftUIColor,
        PaletteColor(0xFF5A5F).swiftUIColor,
    ]
}

extension StatusLevel {
    /// A status word's colour: Busy and the hollow states stay secondary, the rest in their status colour.
    var wordColor: Color {
        switch self {
        case .ok: return .ok
        case .warning: return .waiting
        case .error: return .failed
        case .busy, .off: return Look.ink2
        }
    }
}

extension View {
    /// One reading column, centred.
    func dispatchColumn() -> some View {
        frame(maxWidth: Look.column - 2 * Look.side, alignment: .leading)
            .padding(.horizontal, Look.side)
            .frame(maxWidth: .infinity)
    }
}

// MARK: - by the look

extension View {
    /// A side column in the classic look (§8.1): a card that floats on the page — its own ground, round corners, a
    /// faint ring and a soft shadow —, this far from what is beside it. In the pixel look a square deck with a hard shadow.
    func sideCard(leading: CGFloat = 0, trailing: CGFloat = 0, bottom: CGFloat = 2) -> some View {
        modifier(SideCard(leading: leading, trailing: trailing, bottom: bottom))
    }

    /// A card in the content, one step up (docs/ui-v0.md §9.2, 2026-11-26, user #565: classic版现在很有层次了，但是像素版还是
    /// 很平): in the pixel look a hard shadow 2 pt down and right, solid, no blur — over a ground and a frame it sits on;
    /// nothing in the classic look, whose cards have their own (§8.1).
    func lifted() -> some View { modifier(PixelLift()) }

    /// A place to type, one step down (§9.2): in the pixel look a 1 pt shade along its top and left, as a key's empty
    /// seat; nothing in the classic look.
    func sunk() -> some View { modifier(PixelSink()) }

    /// A frame around a part: 1 px and square in the pixel look; a hairline with round corners in the classic one, the
    /// part clipped to them.
    func framed(_ color: Color = Look.line, radius: CGFloat = Look.cardRadius) -> some View {
        modifier(LookFrame(color: color, radius: radius))
    }

    /// A ground under a part: square in the pixel look, with round corners in the classic one.
    func grounded(_ color: Color, radius: CGFloat = Look.cardRadius) -> some View {
        modifier(LookGround(color: color, radius: radius))
    }
}

private struct SideCard: ViewModifier {
    let leading: CGFloat
    let trailing: CGFloat
    let bottom: CGFloat
    @Environment(\.interfaceLook) private var look
    @Environment(\.holidayTheme) private var holidayTheme
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        if look.isClassic {
            let shape = RoundedRectangle(cornerRadius: Look.panelRadius, style: .continuous)
            content
                .background(Look.sidebar)
                .overlay(alignment: .top) {
                    if holidayTheme.decorationsActive { ChristmasSnowdriftCap() }
                }
                .clipShape(shape)
                .overlay(shape.strokeBorder(Look.ring, lineWidth: 0.5))
                .shadow(color: .black.opacity(scheme == .dark ? 0.5 : 0.08), radius: scheme == .dark ? 12 : 8, y: 2)
                .padding(.leading, leading)
                .padding(.trailing, trailing)
                .padding(.bottom, bottom)
        } else {
            // A deck that floats as the classic card does (§9.2): its own ground a clear step off the window's, a
            // 1 pt frame, a hard shadow 3 pt down and right, the same room round it — square, no blur.
            content
                .background(Look.deck)
                .overlay(Rectangle().strokeBorder(Look.line, lineWidth: 1))
                .background(Rectangle().fill(Color.shadedShadow(dark: scheme == .dark)).offset(x: 3, y: 3))
                .padding(.leading, leading)
                .padding(.trailing, trailing)
                .padding(.bottom, bottom + 2)
        }
    }
}

private struct PixelLift: ViewModifier {
    @Environment(\.interfaceLook) private var look
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        if look.isClassic {
            content
        } else {
            content.background(Rectangle().fill(Color.shadedShadow(dark: scheme == .dark)).offset(x: 2, y: 2))
        }
    }
}

private struct PixelSink: ViewModifier {
    @Environment(\.interfaceLook) private var look
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        if look.isClassic {
            content
        } else {
            let shade = Color.shadedShadow(dark: scheme == .dark)
            content.overlay(alignment: .topLeading) {
                ZStack(alignment: .topLeading) {
                    Rectangle().fill(shade).frame(height: 2).padding(.leading, 1).padding(.top, 1)
                    Rectangle().fill(shade).frame(width: 2).padding(.top, 1).padding(.leading, 1)
                }
                .allowsHitTesting(false)
            }
        }
    }
}

private struct LookFrame: ViewModifier {
    let color: Color
    let radius: CGFloat
    @Environment(\.interfaceLook) private var look

    func body(content: Content) -> some View {
        if look.isClassic {
            let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
            content.clipShape(shape).overlay(shape.strokeBorder(color, lineWidth: 0.5))
        } else {
            content.overlay(Rectangle().strokeBorder(color, lineWidth: 1))
        }
    }
}

private struct LookGround: ViewModifier {
    let color: Color
    let radius: CGFloat
    @Environment(\.interfaceLook) private var look

    func body(content: Content) -> some View {
        if look.isClassic {
            content.background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(color))
        } else {
            content.background(color)
        }
    }
}

/// A short word as the look writes it (ClassicWords: `Waiting` is `Needs You` in the classic look).
struct LookWord: View {
    let word: String
    @Environment(\.interfaceLook) private var look

    init(_ word: String) { self.word = word }

    var body: some View { Text(ClassicWords.word(word, in: look)) }
}

/// A mark that draws a crisp `PixelIcon` in the pixel look and an SF Symbol in the classic look.
struct LookGlyph: View {
    let glyph: String
    let symbol: String
    var size: CGFloat = 12
    var icon: PixelIcon? = nil
    @Environment(\.interfaceLook) private var look

    init(glyph: String = "", symbol: String, size: CGFloat = 12, icon: PixelIcon? = nil) {
        self.glyph = glyph
        self.symbol = symbol
        self.size = size
        self.icon = icon
    }

    init(icon: PixelIcon, symbol: String, size: CGFloat = 12) {
        self.glyph = ""
        self.symbol = symbol
        self.size = size
        self.icon = icon
    }

    var body: some View {
        if look.isClassic {
            Image(systemName: symbol).font(.system(size: size * 0.82, weight: .semibold))
        } else if let resolved = icon ?? PixelIcon.forGlyph(glyph, symbol: symbol) {
            let cell: CGFloat = size >= 22 ? 1.0 : 0.5
            PixelIconView(icon: resolved, cell: cell)
        } else {
            Text(glyph).font(.system(size: size, design: .monospaced))
        }
    }
}

/// A choice's mark: `<x>` `< >` for one of several and `[x]` `[ ]` for several in the pixel look; the system's filled
/// or empty circle and square in the classic one.
struct LookChoice: View {
    let on: Bool
    var multi = false
    var size: CGFloat = 13
    @Environment(\.interfaceLook) private var look

    var body: some View {
        if look.isClassic {
            Image(systemName: multi ? (on ? "checkmark.square.fill" : "square") : (on ? "largecircle.fill.circle" : "circle"))
                .font(.system(size: size))
        } else {
            Text(multi ? (on ? "[x]" : "[ ]") : (on ? "<x>" : "< >")).font(.system(size: size, design: .monospaced))
        }
    }
}

// MARK: - marks

/// A terminal's mark in a list: the amber square blinking while it waits for you (still under Reduce Motion),
/// else the status square.
struct TaskMark: View {
    let level: StatusLevel
    var waiting = false

    var body: some View {
        if waiting { BlinkingSquare() } else { StatusMark(level: level) }
    }
}

/// An agent's 5 × 5 sprite (ui-v0 §7.3), its name on hover.
struct AgentSprite: View {
    let harness: String?

    var body: some View {
        if let harness {
            PixelSprite(rows: PixelArt.agents[harness] ?? PixelArt.agents["pi"]!, pixel: 2, color: Look.ink2, strength: 0.8, shadow: false)
                .help(HarnessName.display(harness))
        }
    }
}

// MARK: - buttons

/// `[ Allow ⌘↩ ]`: a short word in brackets, the key hint faint. In the classic look the word and, smaller, its key.
struct BracketLabel: View {
    let word: String
    var key: String?
    @Environment(\.interfaceLook) private var look

    var body: some View {
        if look.isClassic {
            HStack(spacing: 5) {
                Text(ClassicWords.word(word, in: look))
                if let key { Text(key).font(.system(size: 10.5)).opacity(0.6) }
            }
        } else {
            HStack(spacing: 0) {
                Text("[ \(word) ")
                if let key { Text(key).font(.system(size: 11, design: .monospaced)).foregroundStyle(Look.faint); Text(" ") }
                Text("]")
            }
        }
    }
}

/// The page's text buttons (the demo's `.btn`): monospaced, inverted under the pointer; the primary one filled with ink
/// and signal under the pointer; a destructive one red under the pointer. In the classic look standard buttons: round
/// corners, the primary one filled with the accent, the others a light ground and a hairline, a destructive one in red.
struct BracketButtonStyle: ButtonStyle {
    enum Role { case normal, primary, destructive }
    var role: Role = .normal
    var size: CGFloat = 12.5
    /// As wide as it is given (a row of buttons each as wide as the others), its word in the middle.
    var fill = false

    func makeBody(configuration: Configuration) -> some View {
        BracketButtonBody(configuration: configuration, role: role, size: size, fill: fill)
    }
}

private struct BracketButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let role: BracketButtonStyle.Role
    let size: CGFloat
    var fill = false
    @State private var hovering = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.interfaceLook) private var look

    var body: some View {
        let lit = enabled && (hovering || configuration.isPressed)
        Group {
            if look.isClassic {
                classic(lit, pressed: configuration.isPressed)
            } else {
                configuration.label
                    .font(.system(size: size, design: .monospaced))
                    .lineLimit(1)
                    .fixedSize()
                    .frame(maxWidth: fill ? .infinity : nil)
                    .foregroundStyle(foreground(lit))
                    .padding(.horizontal, role == .primary ? 2 : 0)
                    .background(background(lit))
            }
        }
        .opacity(enabled ? 1 : 0.4)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }

    private func classic(_ lit: Bool, pressed: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: Look.controlRadius, style: .continuous)
        let ground: Color = switch role {
        case .primary: Color.signal.opacity(pressed ? 0.75 : lit ? 0.88 : 1)
        case .destructive: lit ? Color.failed.opacity(0.16) : Look.raised.opacity(0.6)
        case .normal: lit ? Look.raised : Look.raised.opacity(0.6)
        }
        return configuration.label
            .font(.system(size: size - 0.5, weight: role == .primary ? .semibold : .medium))
            .lineLimit(1)
            .fixedSize()
            .frame(maxWidth: fill ? .infinity : nil)
            .foregroundStyle(role == .primary ? Color.white : role == .destructive ? Color.failed : Look.ink)
            .padding(.horizontal, 10)
            .padding(.vertical, 3.5)
            .background(shape.fill(ground))
            .overlay(shape.strokeBorder(role == .primary ? Color.clear : Look.line, lineWidth: 0.5))
    }

    private func foreground(_ lit: Bool) -> Color {
        switch role {
        case .primary: return lit ? .black : Look.ground
        case .destructive: return lit ? .black : Look.ink
        case .normal: return lit ? Look.ground : Look.ink
        }
    }

    private func background(_ lit: Bool) -> Color {
        switch role {
        case .primary: return lit ? .signal : Look.ink
        case .destructive: return lit ? .failed : .clear
        case .normal: return lit ? Look.ink : .clear
        }
    }
}

/// A plain row or card that answers the pointer (its frame brightens) and opens on a click.
struct HoverFrame: ViewModifier {
    var color: Color = Look.line
    @State private var hovering = false
    @Environment(\.interfaceLook) private var look

    func body(content: Content) -> some View {
        content
            .clipShape(RoundedRectangle(cornerRadius: look.isClassic ? Look.cardRadius : 0, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: look.isClassic ? Look.cardRadius : 0, style: .continuous)
                .strokeBorder(hovering ? Look.faint : color, lineWidth: look.isClassic ? 0.5 : 1))
            .onHover { hovering = $0 }
    }
}

// MARK: - floating boxes

/// A 50 % checkerboard of 1 pt cells: a floating box's hard shadow (ui-v0 §7.3).
struct Checker: View {
    var color: Color = Look.faint

    var body: some View {
        Canvas { context, size in
            var path = Path()
            var y: CGFloat = 0
            var row = 0
            while y < size.height {
                var x: CGFloat = row % 2 == 0 ? 0 : 1
                while x < size.width {
                    path.addRect(CGRect(x: x, y: y, width: 1, height: 1))
                    x += 2
                }
                y += 1
                row += 1
            }
            context.fill(path, with: .color(color))
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// A box inside a card (approval, question): 1 px frame — amber while it waits for you — a head bar, the content, and
/// the dithered 6 pt hard shadow; room on the right and below for the shadow.
struct FloatingBox<Content: View>: View {
    let title: String
    var trailing: String = ""
    var waiting = true
    /// The classic look's sign before the title: a warning while it waits for you unless another is named (a question's
    /// mark); none for a box that waits for nothing (a new tab).
    var symbol: String? = nil
    /// A colour of its own for the head bar and the frame (the sealed reply's box: the signal colour); in the classic
    /// look only its sign takes it.
    var tint: Color? = nil
    @ViewBuilder let content: Content
    @Environment(\.interfaceLook) private var look
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if look.isClassic { classic } else { pixel }
    }

    /// The classic look's card: round corners, a warning sign and the title in place of the filled head bar, a tint of
    /// amber while it waits for you, a soft shadow.
    private var classic: some View {
        let shape = RoundedRectangle(cornerRadius: Look.cardRadius, style: .continuous)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                if let name = symbol ?? (waiting ? "exclamationmark.triangle" : nil) {
                    Image(systemName: name).font(.system(size: 12.5, weight: .medium)).foregroundStyle(tint ?? (waiting ? Color.waiting : Look.ink2))
                }
                Text(ClassicWords.word(title, in: look)).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Look.ink).lineLimit(1)
                Spacer(minLength: 8)
                Text(trailing).font(.system(size: 11.5)).foregroundStyle(Look.ink2).lineLimit(1).truncationMode(.middle)
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 2)
            content
        }
        .background {
            shape.fill(Look.panel)
            if waiting { shape.fill(Color.waiting.opacity(0.09)) }
        }
        .overlay(shape.strokeBorder(waiting ? Color.waiting.opacity(0.45) : Look.ring, lineWidth: 0.5))
        .shadow(color: .black.opacity(scheme == .dark ? 0.32 : 0.08), radius: scheme == .dark ? 12 : 10, y: 4)
    }

    private var pixel: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(title).lineLimit(1)
                Spacer(minLength: 8)
                Text(trailing).lineLimit(1).truncationMode(.middle)
            }
            .font(.system(size: 12, design: .monospaced))
            .foregroundStyle(waiting || tint != nil ? Color.black : Look.ground)
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(tint ?? (waiting ? Color.waiting : Look.ink))
            content
        }
        .background(Look.ground)
        .overlay(Rectangle().strokeBorder(tint ?? (waiting ? Color.waiting : Look.ink), lineWidth: 1))
        .background(Checker().offset(x: 6, y: 6))
        .padding(.trailing, 7)
        .padding(.bottom, 7)
    }
}

// MARK: - small labels

/// `// Process`: a page part's label (the demo's `.lbl`); a plain small title in the classic look.
struct PartLabel: View {
    let text: String
    @Environment(\.interfaceLook) private var look
    init(_ text: String) { self.text = text }

    var body: some View {
        if look.isClassic {
            Text(text).font(.system(size: 11, weight: .semibold)).foregroundStyle(Look.ink2)
        } else {
            Text("// \(text)").font(.system(size: 11, design: .monospaced)).tracking(0.44).foregroundStyle(Look.faint)
        }
    }
}

/// Shared empty state across Mac pages (Passwords, Browser, Channels): quiet icon, title, optional detail and actions.
struct EmptyStateView<Actions: View>: View {
    let glyph: String
    let symbol: String
    let title: String
    var message: String? = nil
    var isError = false
    @ViewBuilder var actions: Actions

    init(glyph: String, symbol: String, title: String, message: String? = nil, isError: Bool = false, @ViewBuilder actions: () -> Actions = { EmptyView() }) {
        self.glyph = glyph
        self.symbol = symbol
        self.title = title
        self.message = message
        self.isError = isError
        self.actions = actions()
    }

    var body: some View {
        VStack(spacing: 10) {
            LookGlyph(glyph: glyph, symbol: symbol, size: 24)
                .foregroundStyle(isError ? Color.failed : Look.faint)
            Text(title)
                .mono(13.5, weight: .medium)
                .foregroundStyle(isError ? Color.failed : Look.ink)
            if let message, !message.isEmpty {
                Text(message)
                    .font(.system(size: 12.5))
                    .foregroundStyle(isError ? Color.failed : Look.ink2)
                    .multilineTextAlignment(.center)
                    .lineSpacing(3)
                    .frame(maxWidth: 360)
            }
            actions
                .padding(.top, 4)
        }
        .padding(.horizontal, 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
