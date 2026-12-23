import AgentSwitchKit
import AgentSwitchLive
import AgentSwitchLiveUI
import SwiftUI

// The interface's look on the phone (docs/ui-v0.md §8, 2026-10-04): `pixel`, the visual language of §7, or `classic`, a
// standard app's. The look is handed down the environment from the root; the shared parts (PixelViews, Theme, PixelBox,
// Effects) each draw by it, so the pages are written once. The colours ask where the look is kept at every draw, and the
// root rebuilds what is under it when the setting changes, so nothing keeps the other look's colours.

extension EnvironmentValues {
    /// The look the views under this draw in.
    @Entry var interfaceLook = InterfaceLook.classic
}

/// The root of a screen: the look kept in the settings handed down, the system's blue as the tint in the classic look
/// (the user: 蓝色), and everything under it built again when the look changes. The Home Screen icon is the look's too
/// (HomeIcon): set when the app comes to the front and when the look changes.
private struct FollowsLook: ViewModifier {
    @AppStorage(InterfaceLook.key) private var raw = InterfaceLook.classic.rawValue
    @AppStorage(AppTheme.key) private var themeRaw = AppTheme.system.rawValue
    @Environment(\.scenePhase) private var scenePhase

    private static func applyWindowStyle(_ theme: AppTheme) {
        let style: UIUserInterfaceStyle = switch theme {
        case .system: .unspecified
        case .light: .light
        case .dark: .dark
        }
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows where window.overrideUserInterfaceStyle != style {
                window.overrideUserInterfaceStyle = style
            }
        }
    }

    func body(content: Content) -> some View {
        let look = InterfaceLook.load(raw)
        let theme = AppTheme.load(themeRaw)
        let preferredScheme: ColorScheme? = switch theme {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
        content
            .environment(\.interfaceLook, look)
            .preferredColorScheme(preferredScheme)
            .tint(look.isClassic ? Theme.signal : nil)
            .modifier(LookToggleModifier())
            .id(look)
            .onChange(of: scenePhase, initial: true) { _, phase in
                if phase == .active {
                    HomeIcon.follow(look)
                    Self.applyWindowStyle(theme)
                }
            }
            .onChange(of: theme, initial: true) { _, next in
                Self.applyWindowStyle(next)
            }
            .onChange(of: look) { _, look in HomeIcon.follow(look); ChannelsWidgetFeed.relook() }
    }
}

extension View {
    /// Drawn in the look kept in the settings, and again when it changes. Put where a screen starts: the app's root,
    /// and a sheet's content (what presents the sheet stays, so the sheet stays open across a change).
    func followsLook() -> some View { modifier(FollowsLook()) }
}

/// A short word as the look writes it (`Waiting` → `Needs You`; ClassicWords).
struct LookWord: View {
    let text: String
    @Environment(\.interfaceLook) private var look

    init(_ text: String) { self.text = text }

    var body: some View { Text(ClassicWords.word(text, in: look)) }
}

/// A button's word: `[ Allow ]`, or the word alone in the classic look.
struct ButtonWord: View {
    let word: String
    @Environment(\.interfaceLook) private var look

    init(_ word: String) { self.word = word }

    var body: some View { Text(ClassicWords.button(word, in: look)) }
}

/// A flat Pixel Design System v2 icon in Pixel mode, or the system SF Symbol in Classic mode.
struct LookGlyph: View {
    let glyph: String
    let symbol: String
    var size: CGFloat = 13
    /// The symbol's weight and its size beside the glyph's: a chevron or a cross is small and firm, a bar's button plain.
    var weight: Font.Weight = .semibold
    var scale: CGFloat = 0.85
    var icon: PixelIcon? = nil
    var tier: PixelIcon.Tier? = nil
    @Environment(\.interfaceLook) private var look

    init(glyph: String, symbol: String, size: CGFloat = 13, weight: Font.Weight = .semibold, scale: CGFloat = 0.85, icon: PixelIcon? = nil, tier: PixelIcon.Tier? = nil) {
        self.glyph = glyph
        self.symbol = symbol
        self.size = size
        self.weight = weight
        self.scale = scale
        self.icon = icon
        self.tier = tier
    }

    init(icon: PixelIcon, symbol: String, size: CGFloat = 14, weight: Font.Weight = .semibold, tier: PixelIcon.Tier = .inline) {
        self.glyph = ""
        self.symbol = symbol
        self.size = size
        self.weight = weight
        self.scale = 1.0
        self.icon = icon
        self.tier = tier
    }

    private var resolvedTier: PixelIcon.Tier {
        if let tier { return tier }
        if size >= 17 { return .bar }
        if size <= 11 { return .micro }
        return .inline
    }

    var body: some View {
        if look.isClassic {
            Image(systemName: symbol).font(.system(size: size * scale, weight: weight))
        } else if let resolved = icon ?? PixelIcon.forGlyph(glyph, symbol: symbol) {
            PixelIconView(icon: resolved, tier: resolvedTier)
        } else {
            Text(glyph).font(.system(size: size, design: .monospaced))
        }
    }

    /// `⋯` in a navigation bar: the system's more button in the classic look.
    static var more: LookGlyph { LookGlyph(glyph: "⋯", symbol: "ellipsis.circle", size: 17, weight: .regular, scale: 1.05, icon: .more, tier: .bar) }
    /// A row that leads on.
    static func onward(_ size: CGFloat = 13) -> LookGlyph { LookGlyph(glyph: "›", symbol: "chevron.right", size: size, icon: .chevronRight, tier: .micro) }
    /// A part that folds: open or closed.
    static func fold(open: Bool, size: CGFloat = 12) -> LookGlyph {
        LookGlyph(glyph: open ? "▾" : "▸", symbol: open ? "chevron.down" : "chevron.right", size: size, icon: open ? .chevronDown : .chevronRight, tier: .micro)
    }
}

/// Short words (states, labels, values): monospaced in the pixel look (§7.2.7), the system font in the classic one.
private struct ShortWordFont: ViewModifier {
    let size: CGFloat
    let weight: Font.Weight
    @Environment(\.interfaceLook) private var look

    func body(content: Content) -> some View {
        content.font(.system(size: size, weight: weight, design: look.isClassic ? .default : .monospaced))
    }
}

/// A 1 pt frame: square in the pixel look, round in the classic one.
private struct Framed: ViewModifier {
    let color: Color
    let radius: CGFloat
    @Environment(\.interfaceLook) private var look

    func body(content: Content) -> some View {
        if look.isClassic {
            content.overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(color, lineWidth: 1))
        } else {
            content.overlay(Rectangle().strokeBorder(color, lineWidth: 1))
        }
    }
}

/// A ground: square in the pixel look, round in the classic one.
private struct Grounded: ViewModifier {
    let color: Color
    let radius: CGFloat
    @Environment(\.interfaceLook) private var look

    func body(content: Content) -> some View {
        if look.isClassic {
            content.background(color, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
        } else {
            content.background(color)
        }
    }
}

extension View {
    /// Short words: monospaced, or the system font in the classic look. What is code (a command, a path) keeps
    /// `code()`.
    func mono(_ size: CGFloat = 12, weight: Font.Weight = .regular) -> some View {
        modifier(ShortWordFont(size: size, weight: weight))
    }

    /// Code, commands and paths: monospaced in both looks.
    func code(_ size: CGFloat = 12, weight: Font.Weight = .regular) -> some View {
        font(.system(size: size, weight: weight, design: .monospaced))
    }

    /// A 1 pt frame, round by `radius` in the classic look.
    func framed(_ color: Color, radius: CGFloat = 10) -> some View { modifier(Framed(color: color, radius: radius)) }

    /// A ground, round by `radius` in the classic look.
    func grounded(_ color: Color, radius: CGFloat = 10) -> some View { modifier(Grounded(color: color, radius: radius)) }

    /// A group of rows floating on the page (docs/ui-v0.md §9.2, user #644): in the pixel look a deck — its own ground a
    /// step off the page's, a 1 pt frame, a solid hard shadow 3 pt down and right, no round corners, no blur; in the
    /// classic look a grouped list's card. With the page's side margins.
    func deck() -> some View { modifier(Deck()) }

    /// A card in the content one step up (§9.2): in the pixel look a solid hard shadow 2 pt down and right under the
    /// ground and frame it has; nothing in the classic look.
    func lifted() -> some View { modifier(Lifted()) }
}

private struct Deck: ViewModifier {
    @Environment(\.interfaceLook) private var look

    func body(content: Content) -> some View {
        if look.isClassic {
            content.background(Theme.panel, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .padding(.horizontal, Theme.Space.l)
        } else {
            content
                .background(Theme.deck)
                .overlay(Rectangle().strokeBorder(Theme.line, lineWidth: 1))
                .background(Rectangle().fill(Theme.pixelShadow).offset(x: 3, y: 3))
                .padding(.leading, Theme.Space.l).padding(.trailing, Theme.Space.l - 3).padding(.bottom, 3)
        }
    }
}

private struct Lifted: ViewModifier {
    @Environment(\.interfaceLook) private var look

    func body(content: Content) -> some View {
        if look.isClassic { content } else { content.background(Rectangle().fill(Theme.pixelShadow).offset(x: 2, y: 2)) }
    }
}

/// A form in the look (§9.2): the system's grouped cards in the classic look; in the pixel look square rows on a deck
/// a step off the page — the system's inset cards are round, which the pixel look never is.
struct LookForm<Content: View>: View {
    @ViewBuilder var content: Content
    @Environment(\.interfaceLook) private var look

    var body: some View {
        if look.isClassic {
            Form { content }
        } else {
            List {
                Group { content }
                    .listRowBackground(Theme.panel)
                    .listRowSeparatorTint(Theme.line)
            }
            .listStyle(.grouped)
            .toggleStyle(PixelToggleStyle())
            // Off the screen's edges, as the classic card is: square, on a crisp panel.
            .contentMargins(.horizontal, Theme.Space.l, for: .scrollContent)
            .scrollContentBackground(.hidden)
            .background { Theme.base.ignoresSafeArea() }
        }
    }
}
