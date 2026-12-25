import AgentSwitchKit
import SwiftUI
import UIKit

/// Custom UIKit trait carrying the active palette preference signature (`#5749`).
/// Reading this trait inside `Theme`'s dynamic `UIColor` providers and bridging it via `UITraitBridgedEnvironmentKey`
/// ensures every SwiftUI & UIKit surface across all tabs and pushed views re-resolves palette colors immediately when
/// switching palettes, without changing `System/Light/Dark` or resetting `NavigationStack` state.
struct PaletteSignatureTrait: UITraitDefinition {
    static let defaultValue = ""
    static let affectsColorAppearance = true
}

/// The shared look (docs/ui-v0.md §7, visual language v1; `#5564` Color Palettes & Holiday Themes):
/// Every UI token resolves through `ResolvedPalette.current(dark:look:)` — supporting independent Light & Dark
/// presets (6 + Custom with WCAG AA guard) and Holiday overrides — while leaving raw terminal canvas & ANSI untouched.
enum Theme {
    enum Space {
        static let xs: CGFloat = 4
        static let s: CGFloat = 8
        static let m: CGFloat = 12
        static let l: CGFloat = 16
        static let xl: CGFloat = 24
        /// Between items of the conversation.
        static let item: CGFloat = 20
    }

    /// Square everywhere outside the system's own controls (§7.2.1); round in the classic look (§8: controls 6–8,
    /// cards 10–12, bubbles and the input 14–17).
    enum Radius {
        static var card: CGFloat { InterfaceLook.current.isClassic ? 12 : 0 }
        static var bubble: CGFloat { InterfaceLook.current.isClassic ? 17 : 0 }
        static var control: CGFloat { InterfaceLook.current.isClassic ? 8 : 0 }
    }

    private enum Slot: Hashable {
        case signal, busy, waiting, done, failed
        case base, ink, inkDim, secondaryInk, said, line, raised, panel, deck, pixelShadow, fill, onFill
    }

    /// Caches dynamic `Color(UIColor { ... })` handles per `ResolvedPalette.preferenceSignature()` so steady-state
    /// frames allocate nothing, while changing a palette/holiday yields fresh `Color` identity for instant SwiftUI repaint
    /// without destroying `NavigationStack` state.
    private final class TokenCache: @unchecked Sendable {
        static let shared = TokenCache()
        private let lock = NSLock()
        private var signature = ""
        private var colors: [Slot: Color] = [:]

        func color(_ slot: Slot) -> Color {
            let sig = ResolvedPalette.preferenceSignature()
            lock.lock()
            if sig != signature {
                signature = sig
                colors.removeAll(keepingCapacity: true)
            }
            if let hit = colors[slot] {
                lock.unlock()
                return hit
            }
            lock.unlock()

            let made = Color(uiColor: UIColor { trait in
                _ = trait[PaletteSignatureTrait.self]
                let resolved = ResolvedPalette.current(dark: trait.userInterfaceStyle == .dark, look: InterfaceLook.current)
                return UIColor(rgb: Self.rgb(slot, in: resolved))
            })

            lock.lock()
            if signature == sig {
                colors[slot] = made
            }
            lock.unlock()
            return made
        }

        private static func rgb(_ slot: Slot, in p: ResolvedPalette) -> UInt32 {
            switch slot {
            case .signal: p.signal.hex
            case .busy: p.busy.hex
            case .waiting: p.waiting.hex
            case .done: p.done.hex
            case .failed: p.failed.hex
            case .base: p.ground.hex
            case .ink: p.ink.hex
            case .inkDim: p.inkDim.hex
            case .secondaryInk: p.ink2.hex
            case .said: p.said.hex
            case .line: p.line.hex
            case .raised: p.raised.hex
            case .panel: p.panel.hex
            case .deck: p.deck.hex
            case .pixelShadow: p.pixelShadow.hex
            case .fill: p.fill.hex
            case .onFill: p.onFill.hex
            }
        }
    }

    static var signal: Color { TokenCache.shared.color(.signal) }
    /// At work: cyan in Pixel; accent in Classic.
    static var busy: Color { TokenCache.shared.color(.busy) }
    static var waiting: Color { TokenCache.shared.color(.waiting) }
    /// A profile's colour (docs/profiles-v0.md §3.2): who a terminal runs as, never a state.
    static func profile(_ color: ProfileColor) -> Color { Color(light: color.light, dark: color.dark) }
    static var done: Color { TokenCache.shared.color(.done) }
    static var failed: Color { TokenCache.shared.color(.failed) }
    /// The page canvas (`ground`).
    static var base: Color { TokenCache.shared.color(.base) }
    static var ink: Color { TokenCache.shared.color(.ink) }
    static var inkDim: Color { TokenCache.shared.color(.inkDim) }
    /// §7.3's 次 (second ink): muted UI text and idle icons, lifted for crisp legibility.
    static var secondaryInk: Color { TokenCache.shared.color(.secondaryInk) }
    /// Own-message bubble ground (`said`).
    static var said: Color { TokenCache.shared.color(.said) }
    /// 1 px lines: card frames, rules.
    static var line: Color { TokenCache.shared.color(.line) }
    /// Secondary chips & raised surface step.
    static var raised: Color { TokenCache.shared.color(.raised) }
    /// A card's or floating layer's own ground.
    static var panel: Color { TokenCache.shared.color(.panel) }
    /// A group of rows floating on the page (Pixel deck / Classic card).
    static var deck: Color { TokenCache.shared.color(.deck) }
    /// Code's ground: a wash of ink.
    static var code: Color { ink.opacity(0.07) }
    static var pixelShadow: Color { TokenCache.shared.color(.pixelShadow) }
    /// The highest thinking level's own colour (violet, and its deep start).
    static let top = Color(light: 0x7A3CF0, dark: 0xA98BFF, classicLight: 0x8E5CF7, classicDark: 0xA58BFF)
    static let topDeep = Color(light: 0x3B3FD8, dark: 0x4B4FE0, classicLight: 0x2F3DC8, classicDark: 0x3D4BE0)
    /// Primary button fill: ink in Pixel, accent in Classic.
    static var fill: Color { TokenCache.shared.color(.fill) }
    /// Foreground text/icon on primary button fill (WCAG contrast-selected).
    static var onFill: Color { TokenCache.shared.color(.onFill) }
    static let card = Color.clear
}

extension Color {
    init(rgb: RGBColor) {
        self.init(uiColor: UIColor(rgb: rgb.hex))
    }

    /// A colour by the system's light or dark; with classic values, also by the look kept in settings.
    init(
        light: UInt32, dark: UInt32,
        classicLight: UInt32? = nil, classicDark: UInt32? = nil
    ) {
        self.init(UIColor { trait in
            let isDark = trait.userInterfaceStyle == .dark
            let isClassic = InterfaceLook.current.isClassic
            let classic = (classicLight != nil || classicDark != nil) && isClassic
            return UIColor(rgb: isDark ? (classic ? classicDark ?? dark : dark) : (classic ? classicLight ?? light : light))
        })
    }
}

extension UIColor {
    convenience init(rgb: UInt32) {
        self.init(red: CGFloat((rgb >> 16) & 0xFF) / 255, green: CGFloat((rgb >> 8) & 0xFF) / 255, blue: CGFloat(rgb & 0xFF) / 255, alpha: 1)
    }
}

/// One level of container: a 1 px frame, square (§7.2.1). In the classic look a round card on its own ground.
struct CardStyle: ViewModifier {
    @Environment(\.interfaceLook) private var look
    @Environment(\.paletteSignature) private var paletteSignature

    func body(content: Content) -> some View {
        let _ = paletteSignature
        if look.isClassic {
            content
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.panel, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        } else {
            content
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(Rectangle().strokeBorder(Theme.line, lineWidth: 1))
        }
    }
}

extension View {
    func card() -> some View { modifier(CardStyle()) }
}

/// A square button in brackets, `[ allow ]` (as the web page's .btn): the primary one filled with ink and turning to
/// the signal colour while pressed; the others a 1 px frame; a destructive one says so in red. `expand` fills the width.
/// In the classic look a standard button: the primary one filled with the accent, the others on a quiet ground, round.
struct SquareButtonStyle: ButtonStyle {
    var prominent = false
    var destructive = false
    var expand = true
    @Environment(\.isEnabled) private var enabled
    @Environment(\.interfaceLook) private var look
    @Environment(\.paletteSignature) private var paletteSignature

    func makeBody(configuration: Configuration) -> some View {
        let _ = paletteSignature
        let pressed = configuration.isPressed
        if look.isClassic {
            configuration.label
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(prominent ? Theme.onFill : destructive ? Theme.failed : Theme.ink)
                .padding(.vertical, 10)
                .padding(.horizontal, expand ? 0 : 16)
                .frame(maxWidth: expand ? .infinity : nil)
                .background(prominent ? Theme.fill : Theme.raised, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .opacity(enabled ? (pressed ? 0.7 : 1) : 0.45)
        } else {
            let ink: Color = prominent ? (pressed ? .black : Theme.base) : destructive ? Theme.failed : Theme.ink
            let fill: Color = prominent ? (pressed ? Theme.signal : Theme.fill) : (pressed ? Theme.line : .clear)
            configuration.label
                .mono(14, weight: .medium)
                .foregroundStyle(ink)
                .padding(.vertical, 10)
                .padding(.horizontal, expand ? 0 : 12)
                .frame(maxWidth: expand ? .infinity : nil)
                .background(fill)
                .overlay(Rectangle().strokeBorder(prominent ? fill : Theme.line, lineWidth: 1))
                .opacity(enabled ? 1 : 0.45)
        }
    }
}

/// A square icon-sized button (send, +): ink when it can act, a 1 px frame when not; the signal colour while pressed.
/// In the classic look a disc: the accent when it can act, a quiet ground when not.
struct SquareIconButtonStyle: ButtonStyle {
    var active = true
    var side: CGFloat = 38
    @Environment(\.interfaceLook) private var look
    @Environment(\.paletteSignature) private var paletteSignature

    func makeBody(configuration: Configuration) -> some View {
        let _ = paletteSignature
        let pressed = configuration.isPressed && active
        if look.isClassic {
            configuration.label
                .foregroundStyle(active ? Theme.onFill : Theme.inkDim)
                .frame(width: side - 6, height: side - 6)
                .background(Circle().fill(active ? Theme.fill : Theme.raised))
                .frame(width: side, height: side)
                .opacity(pressed ? 0.7 : 1)
        } else {
            configuration.label
                .foregroundStyle(active ? (pressed ? Color.black : Theme.base) : Theme.inkDim)
                .frame(width: side, height: side)
                .background(active ? (pressed ? Theme.signal : Theme.fill) : Color.clear)
                .overlay(Rectangle().strokeBorder(active ? Color.clear : Theme.line, lineWidth: 1))
        }
    }
}
