import AgentSwitchKit
import AgentSwitchLive
import AgentSwitchLiveUI
import SwiftUI
import UIKit

// The interface's look on the phone (docs/ui-v0.md §8, 2026-10-04): `pixel`, the visual language of §7, or `classic`, a
// standard app's. The look is handed down the environment from the root; the shared parts (PixelViews, Theme, PixelBox,
// Effects) each draw by it, so the pages are written once. The colours ask where the look is kept at every draw, and the
// root rebuilds what is under it when the setting changes, so nothing keeps the other look's colours.

/// Bridges `EnvironmentValues.paletteSignature` to `PaletteSignatureTrait` so `UIColor` dynamic providers,
/// `UIHostingController`s, sheets, and `UIView`s automatically receive trait updates when the palette changes (`#5749`).
private struct PaletteSignatureKey: UITraitBridgedEnvironmentKey {
    static let defaultValue = ""

    static func read(from traitCollection: UITraitCollection) -> String {
        traitCollection[PaletteSignatureTrait.self]
    }

    static func write(to mutableTraits: inout UIMutableTraits, value: String) {
        mutableTraits[PaletteSignatureTrait.self] = value
    }
}

extension EnvironmentValues {
    /// The look the views under this draw in.
    @Entry var interfaceLook = InterfaceLook.classic
    /// The appearance brightness preference (`System`, `Light`, `Dark`).
    @Entry var appTheme = AppTheme.system
    /// Active seasonal holiday theme (independent of `appTheme` and Light/Dark color palettes).
    @Entry var activeHoliday = HolidayTheme.none
    /// When `true`, seasonal decorations overlay the user's chosen Light/Dark palette without changing colors.
    @Entry var holidayDecorationsOnly = false
    /// Changes whenever look, Light/Dark palette, Custom palette, or holiday settings change.
    var paletteSignature: String {
        get { self[PaletteSignatureKey.self] }
        set { self[PaletteSignatureKey.self] = newValue }
    }
}

/// The root of a screen: the look, appearance, color palette, and active holiday kept in settings handed down.
/// Switching `Look` (`Pixel` ↔ `Classic`) rebuilds the root cleanly; switching palettes or holidays updates via
/// `paletteSignature` and `Theme` token cache so pushed `NavigationStack` pages stay open in place.
private struct FollowsLook: ViewModifier {
    @AppStorage(InterfaceLook.key) private var raw = InterfaceLook.classic.rawValue
    @AppStorage(AppTheme.key) private var themeRaw = AppTheme.system.rawValue
    @AppStorage(LightPalettePreset.key) private var lightPaletteRaw = LightPalettePreset.default.rawValue
    @AppStorage(DarkPalettePreset.key) private var darkPaletteRaw = DarkPalettePreset.default.rawValue
    @AppStorage(CustomPalette.lightKey) private var customLightRaw = ""
    @AppStorage(CustomPalette.darkKey) private var customDarkRaw = ""
    @AppStorage(HolidayTheme.activeKey) private var holidayRaw = HolidayTheme.none.rawValue
    @AppStorage(HolidayTheme.decorationsOnlyKey) private var decorationsOnly = false
    @Environment(\.scenePhase) private var scenePhase

    private static func applyWindowStyle(_ theme: AppTheme, signature: String) {
        let style: UIUserInterfaceStyle = switch theme {
        case .system: .unspecified
        case .light: .light
        case .dark: .dark
        }
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows {
                if window.overrideUserInterfaceStyle != style {
                    window.overrideUserInterfaceStyle = style
                }
                if window.traitCollection[PaletteSignatureTrait.self] != signature {
                    window.traitOverrides[PaletteSignatureTrait.self] = signature
                }
            }
        }
    }

    func body(content: Content) -> some View {
        let look = InterfaceLook.load(raw)
        let theme = AppTheme.load(themeRaw)
        let holiday: HolidayTheme = {
            if HolidayTheme.isLaunchChristmasOverride() {
                let args = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
                if let explicit = args[HolidayTheme.activeKey] as? String {
                    return HolidayTheme.load(explicit)
                }
                return .christmas
            }
            return HolidayTheme.load(holidayRaw)
        }()
        let signature = "\(look.rawValue)|\(lightPaletteRaw)|\(darkPaletteRaw)|\(customLightRaw)|\(customDarkRaw)|\(holiday.rawValue)|\(decorationsOnly ? "1" : "0")"
        let preferredScheme: ColorScheme? = switch theme {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
        content
            .environment(\.interfaceLook, look)
            .environment(\.appTheme, theme)
            .environment(\.activeHoliday, holiday)
            .environment(\.holidayDecorationsOnly, decorationsOnly)
            .environment(\.paletteSignature, signature)
            .preferredColorScheme(preferredScheme)
            .tint(look.isClassic ? Theme.signal : nil)
            .modifier(LookToggleModifier())
            .id(look.rawValue)
            .onChange(of: scenePhase, initial: true) { _, phase in
                if phase == .active {
                    HomeIcon.follow(look)
                    Self.applyWindowStyle(theme, signature: signature)
                }
            }
            .onChange(of: theme, initial: true) { _, next in
                Self.applyWindowStyle(next, signature: signature)
            }
            .onChange(of: signature, initial: true) { _, next in
                Self.applyWindowStyle(theme, signature: next)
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
    @Environment(\.paletteSignature) private var paletteSignature

    func body(content: Content) -> some View {
        let _ = paletteSignature
        if look.isClassic {
            content.background(Theme.panel, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .christmasSnowdrift(radius: 12, compact: true)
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
    @Environment(\.paletteSignature) private var paletteSignature

    func body(content: Content) -> some View {
        let _ = paletteSignature
        if look.isClassic { content } else { content.background(Rectangle().fill(Theme.pixelShadow).offset(x: 2, y: 2)) }
    }
}

/// A form in the look (§9.2): the system's grouped cards in the classic look; in the pixel look square rows on a deck
/// a step off the page — with the same 1 pt `Theme.line` frame and 3 pt solid `Theme.pixelShadow` hard shadow as `deck()`
/// (`RoomsTab`) and Android's `FormSection` — while keeping `List` intact for swipe actions, `.onDelete`, and `.refreshable`.
struct LookForm<Content: View>: View {
    @ViewBuilder var content: Content
    @Environment(\.interfaceLook) private var look
    @Environment(\.paletteSignature) private var paletteSignature

    var body: some View {
        let _ = paletteSignature
        if look.isClassic {
            Form {
                Group { content }
                    .listRowBackground(Theme.panel)
            }
            .scrollContentBackground(.hidden)
            .background { ChristmasPageBackground(scanlines: false) }
        } else {
            List {
                Group { content }
                    .listRowBackground(PixelFormRowSurface(signature: paletteSignature))
                    .listRowSeparatorTint(Theme.line)
            }
            .listStyle(.grouped)
            .toggleStyle(PixelToggleStyle())
            // Off the screen's edges, as `deck()` and the classic card are: square, on a crisp deck with hard shadow.
            .contentMargins(.horizontal, Theme.Space.l, for: .scrollContent)
            .scrollContentBackground(.hidden)
            .background { ChristmasPageBackground(scanlines: false) }
        }
    }
}

/// Row background used by `LookForm` in Pixel mode: fills with `Theme.deck` and installs a lightweight non-interactive
/// deck decorator on the enclosing `UICollectionView` to draw each section's 1 pt `Theme.line` border and 3 pt solid
/// `Theme.pixelShadow` hard shadow — matching `deck()` and Android's `FormSection`.
private struct PixelFormRowSurface: UIViewRepresentable {
    let signature: String
    func makeUIView(context: Context) -> PixelFormRowMarkerView { PixelFormRowMarkerView() }
    func updateUIView(_ uiView: PixelFormRowMarkerView, context: Context) {
        let _ = signature
        uiView.backgroundColor = UIColor(Theme.deck)
        uiView.syncDeck()
    }
}

private final class PixelFormRowMarkerView: UIView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor(Theme.deck)
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) { fatalError() }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        syncDeck()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        syncDeck()
    }

    func syncDeck() {
        var view: UIView? = superview
        while let current = view {
            if let collectionView = current as? UICollectionView {
                PixelFormDeckHost.attach(to: collectionView).scheduleUpdate()
                return
            }
            view = current.superview
        }
    }
}

/// Non-interactive layers attached to a Pixel `LookForm`'s `UICollectionView`:
/// - `shadowView` (behind cells): 3 pt offset solid `Theme.pixelShadow` under each deck section
/// - `borderView` (above cells): 1 pt crisp `Theme.line` stroke framing each deck section
private final class PixelFormDeckHost: UIView {
    private static let hostTag = 0x5049_5844 // "PIXD"

    private weak var collectionView: UICollectionView?
    private let shadowLayer = CAShapeLayer()
    private let borderView = UIView()
    private let borderLayer = CAShapeLayer()
    private var observations: [NSKeyValueObservation] = []
    private var scheduled = false

    static func attach(to collectionView: UICollectionView) -> PixelFormDeckHost {
        if let existing = collectionView.subviews.first(where: { $0.tag == hostTag }) as? PixelFormDeckHost {
            return existing
        }
        let host = PixelFormDeckHost(collectionView: collectionView)
        collectionView.insertSubview(host, at: 0)
        collectionView.addSubview(host.borderView)
        return host
    }

    private init(collectionView: UICollectionView) {
        self.collectionView = collectionView
        super.init(frame: .zero)
        tag = Self.hostTag
        isUserInteractionEnabled = false
        backgroundColor = .clear
        layer.zPosition = -100
        shadowLayer.strokeColor = nil
        layer.addSublayer(shadowLayer)

        borderView.isUserInteractionEnabled = false
        borderView.backgroundColor = .clear
        borderView.layer.zPosition = 100
        borderLayer.fillColor = nil
        borderLayer.lineWidth = 1
        borderView.layer.addSublayer(borderLayer)

        observations.append(collectionView.observe(\.contentSize, options: [.new]) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.scheduleUpdate() }
        })
        observations.append(collectionView.observe(\.bounds, options: [.new]) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.scheduleUpdate() }
        })
        registerForTraitChanges([UITraitUserInterfaceStyle.self, PaletteSignatureTrait.self]) { (self: Self, _) in
            self.applyColors()
        }
        applyColors()
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        observations.forEach { $0.invalidate() }
    }

    func scheduleUpdate() {
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.scheduled = false
            self.updatePaths()
        }
    }

    private func applyColors() {
        shadowLayer.fillColor = UIColor(Theme.pixelShadow).resolvedColor(with: traitCollection).cgColor
        borderLayer.strokeColor = UIColor(Theme.line).resolvedColor(with: traitCollection).cgColor
    }

    private func updatePaths() {
        guard let cv = collectionView else { return }
        applyColors()
        let shadowPath = UIBezierPath()
        let borderPath = UIBezierPath()
        let sections = cv.numberOfSections
        // Map visible cells by section so rows that opt out with `.listRowBackground(Color.clear)` are not framed.
        var markedBySection: [Int: [CGRect]] = [:]
        var unmarkedSections = Set<Int>()
        for cell in cv.visibleCells {
            guard let ip = cv.indexPath(for: cell) else { continue }
            if hasMarker(in: cell) {
                markedBySection[ip.section, default: []].append(cell.frame)
            } else {
                unmarkedSections.insert(ip.section)
            }
        }
        for section in 0..<sections {
            let count = cv.numberOfItems(inSection: section)
            guard count > 0 else { continue }
            let rect: CGRect?
            if unmarkedSections.contains(section) {
                guard let frames = markedBySection[section], !frames.isEmpty else { continue }
                rect = frames.reduce(frames[0]) { $0.union($1) }
            } else if let first = cv.layoutAttributesForItem(at: IndexPath(item: 0, section: section))?.frame,
                      let last = cv.layoutAttributesForItem(at: IndexPath(item: count - 1, section: section))?.frame {
                rect = first.union(last)
            } else {
                rect = nil
            }
            guard let rect, rect.width > 1, rect.height > 1 else { continue }
            shadowPath.append(UIBezierPath(rect: rect.offsetBy(dx: 3, dy: 3)))
            borderPath.append(UIBezierPath(rect: rect.insetBy(dx: 0.5, dy: 0.5)))
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shadowLayer.path = shadowPath.cgPath
        borderLayer.path = borderPath.cgPath
        CATransaction.commit()
    }

    private func hasMarker(in view: UIView) -> Bool {
        if view is PixelFormRowMarkerView { return true }
        for sub in view.subviews where hasMarker(in: sub) { return true }
        return false
    }
}
