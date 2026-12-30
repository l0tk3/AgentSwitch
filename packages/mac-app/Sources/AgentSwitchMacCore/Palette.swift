import Foundation

/// Explicit sRGB 24-bit color value with pure HSL/HSB helpers and WCAG 2.1 relative luminance & contrast math.
public struct PaletteColor: Equatable, Hashable, Sendable {
    public let hex: UInt32

    public init(_ hex: UInt32) {
        self.hex = hex & 0x00FF_FFFF
    }

    public init?(hexString: String) {
        let trimmed = hexString.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleaned = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
        guard cleaned.count == 6, let parsed = UInt32(cleaned, radix: 16) else { return nil }
        self.hex = parsed & 0x00FF_FFFF
    }

    public init(r: Double, g: Double, b: Double) {
        let rc = UInt32((Self.clamp01(r) * 255).rounded())
        let gc = UInt32((Self.clamp01(g) * 255).rounded())
        let bc = UInt32((Self.clamp01(b) * 255).rounded())
        self.hex = (rc << 16) | (gc << 8) | bc
    }

    public var r: Double { Double((hex >> 16) & 0xFF) / 255.0 }
    public var g: Double { Double((hex >> 8) & 0xFF) / 255.0 }
    public var b: Double { Double(hex & 0xFF) / 255.0 }

    public var hexString: String {
        String(format: "#%06X", hex)
    }

    public func blended(with other: PaletteColor, fraction t: Double) -> PaletteColor {
        let f = Self.clamp01(t)
        return PaletteColor(
            r: r + (other.r - r) * f,
            g: g + (other.g - g) * f,
            b: b + (other.b - b) * f
        )
    }

    public func darkened(by fraction: Double) -> PaletteColor {
        blended(with: PaletteColor(0x000000), fraction: fraction)
    }

    public func lightened(by fraction: Double) -> PaletteColor {
        blended(with: PaletteColor(0xFFFFFF), fraction: fraction)
    }

    /// HSL components: `h` in `0..<360`, `s` and `l` in `0...1`.
    public var hsl: (h: Double, s: Double, l: Double) {
        let mx = max(r, max(g, b))
        let mn = min(r, min(g, b))
        let l = (mx + mn) * 0.5
        let d = mx - mn
        guard d > 1e-6 else { return (0, 0, l) }
        let s = l > 0.5 ? d / (2.0 - mx - mn) : d / (mx + mn)
        let hRaw: Double
        if mx == r {
            hRaw = ((g - b) / d) + (g < b ? 6.0 : 0.0)
        } else if mx == g {
            hRaw = ((b - r) / d) + 2.0
        } else {
            hRaw = ((r - g) / d) + 4.0
        }
        return ((hRaw * 60.0).truncatingRemainder(dividingBy: 360.0), s, l)
    }

    public init(h: Double, s: Double, l: Double) {
        let hh = ((h.truncatingRemainder(dividingBy: 360.0)) + 360.0).truncatingRemainder(dividingBy: 360.0) / 360.0
        let ss = Self.clamp01(s)
        let ll = Self.clamp01(l)
        if ss < 1e-6 {
            self.init(r: ll, g: ll, b: ll)
            return
        }
        let q = ll < 0.5 ? ll * (1.0 + ss) : ll + ss - ll * ss
        let p = 2.0 * ll - q
        func channel(_ tIn: Double) -> Double {
            var t = tIn
            if t < 0 { t += 1 }
            if t > 1 { t -= 1 }
            if t < 1.0 / 6.0 { return p + (q - p) * 6.0 * t }
            if t < 0.5 { return q }
            if t < 2.0 / 3.0 { return p + (q - p) * (2.0 / 3.0 - t) * 6.0 }
            return p
        }
        self.init(r: channel(hh + 1.0 / 3.0), g: channel(hh), b: channel(hh - 1.0 / 3.0))
    }

    /// HSB/HSV components: `h` in `0..<360`, `s` and `b` in `0...1`.
    public var hsb: (h: Double, s: Double, b: Double) {
        let mx = max(r, max(g, b))
        let mn = min(r, min(g, b))
        let d = mx - mn
        let bri = mx
        let sat = mx > 1e-6 ? d / mx : 0
        guard d > 1e-6 else { return (0, sat, bri) }
        let hRaw: Double
        if mx == r {
            hRaw = ((g - b) / d) + (g < b ? 6.0 : 0.0)
        } else if mx == g {
            hRaw = ((b - r) / d) + 2.0
        } else {
            hRaw = ((r - g) / d) + 4.0
        }
        return ((hRaw * 60.0).truncatingRemainder(dividingBy: 360.0), sat, bri)
    }

    public init(h: Double, s: Double, b: Double) {
        let hh = ((h.truncatingRemainder(dividingBy: 360.0)) + 360.0).truncatingRemainder(dividingBy: 360.0)
        let ss = Self.clamp01(s)
        let bb = Self.clamp01(b)
        let c = bb * ss
        let x = c * (1.0 - abs((hh / 60.0).truncatingRemainder(dividingBy: 2.0) - 1.0))
        let m = bb - c
        let (rp, gp, bp): (Double, Double, Double) = switch hh {
        case 0..<60: (c, x, 0)
        case 60..<120: (x, c, 0)
        case 120..<180: (0, c, x)
        case 180..<240: (0, x, c)
        case 240..<300: (x, 0, c)
        default: (c, 0, x)
        }
        self.init(r: rp + m, g: gp + m, b: bp + m)
    }

    /// WCAG 2.1 relative luminance (`0.0` pure black .. `1.0` pure white).
    public var relativeLuminance: Double {
        func linear(_ c: Double) -> Double {
            c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
    }

    /// WCAG 2.1 contrast ratio (`1.0` .. `21.0`).
    public static func contrastRatio(_ fg: PaletteColor, _ bg: PaletteColor) -> Double {
        let l1 = fg.relativeLuminance
        let l2 = bg.relativeLuminance
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }

    public static func contrastRatio(_ fgHex: UInt32, _ bgHex: UInt32) -> Double {
        contrastRatio(PaletteColor(fgHex), PaletteColor(bgHex))
    }

    private static func clamp01(_ v: Double) -> Double {
        min(1.0, max(0.0, v))
    }
}

/// Curated Light palette presets + Custom (`palette.light`).
public enum LightPaletteID: String, CaseIterable, Codable, Sendable, Identifiable {
    case `default`
    case winterFrost
    case warmPaper
    case matchaMist
    case lavenderCloud
    case roseQuartz
    case custom

    public static let key = "palette.light"
    public static let presets: [LightPaletteID] = [
        .default, .winterFrost, .warmPaper, .matchaMist, .lavenderCloud, .roseQuartz,
    ]

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .default: return "Default"
        case .winterFrost: return "Winter Frost"
        case .warmPaper: return "Warm Paper"
        case .matchaMist: return "Matcha Mist"
        case .lavenderCloud: return "Lavender Cloud"
        case .roseQuartz: return "Rose Quartz"
        case .custom: return "Custom"
        }
    }

    public var shortLabel: String {
        switch self {
        case .default: return "Default"
        case .winterFrost: return "Winter"
        case .warmPaper: return "Warm"
        case .matchaMist: return "Matcha"
        case .lavenderCloud: return "Lavender"
        case .roseQuartz: return "Rose"
        case .custom: return "Custom"
        }
    }
}

/// Curated Dark palette presets + Custom (`palette.dark`).
public enum DarkPaletteID: String, CaseIterable, Codable, Sendable, Identifiable {
    case `default`
    case pineNight
    case midnightSlate
    case nordicFrost
    case warmEspresso
    case oledBlack
    case custom

    public static let key = "palette.dark"
    public static let presets: [DarkPaletteID] = [
        .default, .pineNight, .midnightSlate, .nordicFrost, .warmEspresso, .oledBlack,
    ]

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .default: return "Default"
        case .pineNight: return "Pine Night"
        case .midnightSlate: return "Midnight Slate"
        case .nordicFrost: return "Nordic Frost"
        case .warmEspresso: return "Warm Espresso"
        case .oledBlack: return "OLED Black"
        case .custom: return "Custom"
        }
    }

    public var shortLabel: String {
        switch self {
        case .default: return "Default"
        case .pineNight: return "Pine"
        case .midnightSlate: return "Midnight"
        case .nordicFrost: return "Nordic"
        case .warmEspresso: return "Warm"
        case .oledBlack: return "OLED"
        case .custom: return "Custom"
        }
    }
}

/// User-customized 4-slot palette serialized as JSON under `palette.custom.light` / `palette.custom.dark`.
public struct CustomPalette: Equatable, Codable, Sendable {
    public static let lightKey = "palette.custom.light"
    public static let darkKey = "palette.custom.dark"

    public var base: String
    public var accent: String
    public var ground: String
    public var chrome: String
    public var said: String

    public init(base: String, accent: String, ground: String, chrome: String, said: String) {
        self.base = base
        self.accent = accent
        self.ground = ground
        self.chrome = chrome
        self.said = said
    }

    public var accentColor: PaletteColor { PaletteColor(hexString: accent) ?? PaletteColor(0x1D6CE0) }
    public var groundColor: PaletteColor { PaletteColor(hexString: ground) ?? PaletteColor(0xF5F8FC) }
    public var chromeColor: PaletteColor { PaletteColor(hexString: chrome) ?? PaletteColor(0xEBF1F8) }
    public var saidColor: PaletteColor { PaletteColor(hexString: said) ?? PaletteColor(0xE8EFF7) }

    public static func seed(light id: LightPaletteID) -> CustomPalette {
        let baseID: LightPaletteID = (id == .custom) ? .winterFrost : id
        let p = PaletteResolver.preset(light: baseID, classic: true)
        return CustomPalette(
            base: baseID.rawValue,
            accent: PaletteColor(p.signal ?? 0x007AFF).hexString,
            ground: PaletteColor(p.ground).hexString,
            chrome: PaletteColor(p.chrome).hexString,
            said: PaletteColor(p.said).hexString
        )
    }

    public static func seed(dark id: DarkPaletteID) -> CustomPalette {
        let baseID: DarkPaletteID = (id == .custom) ? .midnightSlate : id
        let p = PaletteResolver.preset(dark: baseID, classic: true)
        return CustomPalette(
            base: baseID.rawValue,
            accent: PaletteColor(p.signal ?? 0x0A84FF).hexString,
            ground: PaletteColor(p.ground).hexString,
            chrome: PaletteColor(p.chrome).hexString,
            said: PaletteColor(p.said).hexString
        )
    }

    public func jsonString() -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public static func decode(from json: String?) -> CustomPalette? {
        guard let json, !json.isEmpty, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(CustomPalette.self, from: data)
    }

    public static func load(dark: Bool, from defaults: UserDefaults = .standard) -> CustomPalette? {
        decode(from: defaults.string(forKey: dark ? darkKey : lightKey))
    }

    public func save(dark: Bool, to defaults: UserDefaults = .standard) {
        if let json = jsonString() {
            defaults.set(json, forKey: dark ? Self.darkKey : Self.lightKey)
            if defaults === UserDefaults.standard { PaletteCache.shared.forget() }
        }
    }
}

/// Complete flat color token set resolved for `(classic, dark)`.
/// Raw terminal ANSI colors are deliberately excluded so terminals remain 100% untouched.
public struct ResolvedPalette: Equatable, Sendable {
    public let ground: UInt32
    public let terminalGround: UInt32
    public let chrome: UInt32
    public let panel: UInt32
    public let raised: UInt32
    public let hover: UInt32
    public let said: UInt32
    public let line: UInt32
    public let ring: UInt32
    public let deck: UInt32
    public let pixelShadow: UInt32
    public let ink: UInt32
    public let ink2: UInt32
    public let inkDim: UInt32
    /// `nil` for Classic Default Light/Dark so macOS `.controlAccentColor` continues to apply.
    public let signal: UInt32?
    public let busy: UInt32?
    public let waiting: UInt32
    public let ok: UInt32
    public let failed: UInt32
    public let onFill: UInt32
    public let accentWasClamped: Bool
    public let textContrast: Double
    public let accentContrast: Double

    public var previewAccent: UInt32 { signal ?? 0x007AFF }
}

/// Pure preset lookup, custom palette derivation with WCAG AA contrast guard, and holiday precedence resolution.
public enum PaletteResolver {
    public static func contrastRatio(_ fg: PaletteColor, _ bg: PaletteColor) -> Double {
        PaletteColor.contrastRatio(fg, bg)
    }

    public static func resolve(
        classic: Bool,
        dark: Bool,
        lightID: LightPaletteID,
        darkID: DarkPaletteID,
        customLight: CustomPalette?,
        customDark: CustomPalette?,
        activeHoliday: HolidayTheme,
        decorationsOnly: Bool
    ) -> ResolvedPalette {
        if !decorationsOnly {
            switch activeHoliday {
            case .christmas:
                return christmasHoliday(classic: classic, dark: dark)
            case .newYear:
                return newYearHoliday(classic: classic, dark: dark)
            case .none:
                break
            }
        }
        if dark {
            if darkID == .custom, let customDark {
                return derive(dark: true, classic: classic, custom: customDark)
            }
            return preset(dark: darkID == .custom ? .midnightSlate : darkID, classic: classic)
        } else {
            if lightID == .custom, let customLight {
                return derive(dark: false, classic: classic, custom: customLight)
            }
            return preset(light: lightID == .custom ? .winterFrost : lightID, classic: classic)
        }
    }

    /// Exact Christmas holiday palette (preserving the approved v1.5.40–v1.5.46 festive Light/Dark × Classic/Pixel colors).
    public static func christmasHoliday(classic: Bool, dark: Bool) -> ResolvedPalette {
        if dark {
            let ground: UInt32 = classic ? 0x0B110E : 0x050907
            let chrome: UInt32 = 0x131C17
            let panel: UInt32 = classic ? 0x15201A : 0x101A15
            let raised: UInt32 = classic ? 0x1C2B23 : 0x192720
            let hover: UInt32 = classic ? 0x203228 : 0x17251E
            let said: UInt32 = classic ? 0x1A2821 : 0x131F19
            let line: UInt32 = classic ? 0x25342C : 0x24352B
            let ring: UInt32 = 0x2C4035
            let deck: UInt32 = classic ? 0x131C17 : 0x0E1612
            let shadow: UInt32 = 0x0D1510
            let ink: UInt32 = classic ? 0xEEF2EE : 0xECEAE4
            let ink2: UInt32 = 0xA0B2A6
            let inkDim: UInt32 = 0x73877A
            let signal: UInt32 = classic ? 0xE5484D : 0xFF4757
            let busy: UInt32 = classic ? 0xE5484D : 0x5EE07E
            return makeResolved(
                ground: ground, terminalGround: 0x000000, chrome: chrome, panel: panel, raised: raised,
                hover: hover, said: said, line: line, ring: ring, deck: deck, pixelShadow: shadow,
                ink: ink, ink2: ink2, inkDim: inkDim, signal: signal, busy: busy,
                waiting: classic ? 0xF5B942 : 0xFFB000, ok: classic ? 0x34C77B : 0x5EE07E, failed: 0xFF5A36
            )
        } else {
            let ground: UInt32 = classic ? 0xF5F8FC : 0xF3F7FB
            let chrome: UInt32 = 0xEBF1F8
            let panel: UInt32 = classic ? 0xFFFFFF : 0xF9FBFD
            let raised: UInt32 = classic ? 0xE2EAF3 : 0xDFE8F2
            let hover: UInt32 = classic ? 0xDCE6F1 : 0xE0E9F3
            let said: UInt32 = classic ? 0xE8EFF7 : 0xE7EEF6
            let line: UInt32 = classic ? 0xCFDCE9 : 0xC7D4E3
            let ring: UInt32 = 0xC2D2E2
            let deck: UInt32 = classic ? 0xEBF1F8 : 0xE8EFF7
            let shadow: UInt32 = 0xBBC9DA
            let ink: UInt32 = classic ? 0x17202A : 0x151B22
            let ink2: UInt32 = classic ? 0x485869 : 0x485564
            let inkDim: UInt32 = classic ? 0x6B7D90 : 0x697788
            let signal: UInt32 = classic ? 0xC82834 : 0xC81E38
            let busy: UInt32 = classic ? 0xC82834 : 0x1E874B
            return makeResolved(
                ground: ground, terminalGround: ground, chrome: chrome, panel: panel, raised: raised,
                hover: hover, said: said, line: line, ring: ring, deck: deck, pixelShadow: shadow,
                ink: ink, ink2: ink2, inkDim: inkDim, signal: signal, busy: busy,
                waiting: classic ? 0xC47F00 : 0xB87000, ok: 0x1E874B, failed: 0xD9381E
            )
        }
    }

    /// Unified New Year's Day holiday palette (Dark: Midnight Champagne Gold; Light L1: Morning Frost & Midnight Blue).
    public static func newYearHoliday(classic: Bool, dark: Bool) -> ResolvedPalette {
        if dark {
            let ground: UInt32 = classic ? 0x0B0F1A : 0x060810
            let chrome: UInt32 = classic ? 0x121829 : 0x0E1322
            let panel: UInt32 = classic ? 0x151D30 : 0x111728
            let raised: UInt32 = classic ? 0x1E2840 : 0x192138
            let hover: UInt32 = classic ? 0x222E49 : 0x171F34
            let said: UInt32 = classic ? 0x222A42 : 0x1A223A
            let line: UInt32 = classic ? 0x283450 : 0x26314C
            let ring: UInt32 = 0x334266
            let deck: UInt32 = classic ? 0x121829 : 0x0E1322
            let shadow: UInt32 = 0x080B14
            let ink: UInt32 = classic ? 0xF4EFE6 : 0xF2EDE4
            let ink2: UInt32 = classic ? 0xAEB5C7 : 0xA8B0C4
            let inkDim: UInt32 = classic ? 0x7A839B : 0x76809A
            let signal: UInt32 = classic ? 0xE8B949 : 0xF5C451
            let busy: UInt32 = classic ? 0xE8B949 : 0x5AD2FF
            return makeResolved(
                ground: ground, terminalGround: 0x000000, chrome: chrome, panel: panel, raised: raised,
                hover: hover, said: said, line: line, ring: ring, deck: deck, pixelShadow: shadow,
                ink: ink, ink2: ink2, inkDim: inkDim, signal: signal, busy: busy,
                waiting: classic ? 0xF58B2E : 0xFFB020, ok: classic ? 0x38C985 : 0x5EE088, failed: classic ? 0xF25C54 : 0xFF5A52
            )
        } else {
            let ground: UInt32 = classic ? 0xF7F9FC : 0xF5F7FB
            let chrome: UInt32 = classic ? 0xEEF2F8 : 0xEBF0F7
            let panel: UInt32 = classic ? 0xFFFFFF : 0xFCFDFE
            let raised: UInt32 = classic ? 0xE4EAF4 : 0xE1E8F3
            let hover: UInt32 = classic ? 0xDCE4F0 : 0xDAE2EF
            let said: UInt32 = classic ? 0xF0F4FA : 0xEDF2F9
            let line: UInt32 = classic ? 0xD5DFEE : 0xCCD7E8
            let ring: UInt32 = 0xC4D1E4
            let deck: UInt32 = classic ? 0xEEF2F8 : 0xEBF0F7
            let shadow: UInt32 = classic ? 0xC4D1E4 : 0xBCC9DC
            let ink: UInt32 = classic ? 0x151B28 : 0x141926
            let ink2: UInt32 = classic ? 0x465066 : 0x444E63
            let inkDim: UInt32 = classic ? 0x626E85 : 0x606B82
            let signal: UInt32 = classic ? 0x24468E : 0x1E3F8A
            let busy: UInt32 = classic ? 0x24468E : 0x147299
            return makeResolved(
                ground: ground, terminalGround: ground, chrome: chrome, panel: panel, raised: raised,
                hover: hover, said: said, line: line, ring: ring, deck: deck, pixelShadow: shadow,
                ink: ink, ink2: ink2, inkDim: inkDim, signal: signal, busy: busy,
                waiting: classic ? 0xB85E0B : 0xB55808, ok: classic ? 0x1B7F4B : 0x1C7D47, failed: classic ? 0xC9352E : 0xC72E28
            )
        }
    }

    public static func preset(light id: LightPaletteID, classic: Bool) -> ResolvedPalette {
        switch id {
        case .default:
            if classic {
                return makeResolved(
                    ground: 0xFFFFFF, terminalGround: 0xFFFFFF, chrome: 0xF1F2F6, panel: 0xF7F8FA,
                    raised: 0xE9EBF0, hover: 0xE1E4EB, said: 0xE9EBF0, line: 0xDFE2E8, ring: 0xD2D6DF,
                    deck: 0xF1F2F6, pixelShadow: 0xCFC9BC, ink: 0x1D1D1F, ink2: 0x4A4A4F, inkDim: 0x6E6E73,
                    signal: nil, busy: nil, waiting: 0xFF9500, ok: 0x34C759, failed: 0xFF3B30
                )
            } else {
                return makeResolved(
                    ground: 0xFAF9F6, terminalGround: 0xFAF9F6, chrome: 0xF1F2F6, panel: 0xF3F1EC,
                    raised: 0xEAE7E0, hover: 0xEFEDE7, said: 0xEDEAE3, line: 0xDCD8CF, ring: 0xD2D6DF,
                    deck: 0xF2F0EB, pixelShadow: 0xCFC9BC, ink: 0x151413, ink2: 0x524E48, inkDim: 0x6E6960,
                    signal: 0xE0106E, busy: 0x0086A8, waiting: 0xC27400, ok: 0x3F8F00, failed: 0xD7261B
                )
            }
        case .winterFrost, .custom:
            return curatedLight(
                classic: classic, ground: 0xF5F8FC, chrome: 0xEBF1F8, panel: 0xFFFFFF, said: 0xE8EFF7,
                line: 0xCFDCE9, ink: 0x17202A, ink2: 0x485869, inkDim: 0x6B7D90, accent: 0x1D6CE0
            )
        case .warmPaper:
            return curatedLight(
                classic: classic, ground: 0xFBF8F3, chrome: 0xF3EDE2, panel: 0xFFFDF9, said: 0xEFE7DA,
                line: 0xE4DACB, ink: 0x241E18, ink2: 0x5C5145, inkDim: 0x7C7062, accent: 0xC2562A
            )
        case .matchaMist:
            return curatedLight(
                classic: classic, ground: 0xF4F8F4, chrome: 0xE8F0E8, panel: 0xFFFFFF, said: 0xE5EFE7,
                line: 0xCEDDD0, ink: 0x17241B, ink2: 0x4A5E50, inkDim: 0x6A7E70, accent: 0x1E824C
            )
        case .lavenderCloud:
            return curatedLight(
                classic: classic, ground: 0xF7F5FC, chrome: 0xEEEAF8, panel: 0xFFFFFF, said: 0xEBE5F7,
                line: 0xDBD4EE, ink: 0x1E1A2B, ink2: 0x554E6B, inkDim: 0x736C8A, accent: 0x6D4AFF
            )
        case .roseQuartz:
            return curatedLight(
                classic: classic, ground: 0xFBF6F7, chrome: 0xF4E9EC, panel: 0xFFFFFF, said: 0xF4E7EA,
                line: 0xE8D3D8, ink: 0x26181C, ink2: 0x644A52, inkDim: 0x826770, accent: 0xC82848
            )
        }
    }

    public static func preset(dark id: DarkPaletteID, classic: Bool) -> ResolvedPalette {
        switch id {
        case .default:
            if classic {
                return makeResolved(
                    ground: 0x0D0E10, terminalGround: 0x000000, chrome: 0x191A1E, panel: 0x17181C,
                    raised: 0x1F2025, hover: 0x24252B, said: 0x1F2025, line: 0x26272C, ring: 0x2A2B31,
                    deck: 0x191A1E, pixelShadow: 0x2C2A28, ink: 0xEDEDF0, ink2: 0xA2A2A8, inkDim: 0x6C6C72,
                    signal: nil, busy: nil, waiting: 0xFF9F0A, ok: 0x30D158, failed: 0xFF453A
                )
            } else {
                return makeResolved(
                    ground: 0x000000, terminalGround: 0x000000, chrome: 0x191A1E, panel: 0x121212,
                    raised: 0x1F1F1F, hover: 0x1A1A1A, said: 0x151515, line: 0x262524, ring: 0x2A2B31,
                    deck: 0x141414, pixelShadow: 0x2C2A28, ink: 0xECEAE4, ink2: 0xACA9A2, inkDim: 0x7E7B75,
                    signal: 0xFF2E88, busy: 0x2EE6FF, waiting: 0xFFB000, ok: 0x9BE22D, failed: 0xFF4A3D
                )
            }
        case .pineNight:
            return curatedDark(
                classic: classic, ground: 0x0B110E, chrome: 0x131C17, panel: 0x15201A, said: 0x1A2821,
                line: 0x25342C, ink: 0xEEF2EE, ink2: 0xA0B2A6, inkDim: 0x73877A, accent: 0x34C77B, pixelShadow: 0x0D1510
            )
        case .midnightSlate, .custom:
            return curatedDark(
                classic: classic, ground: 0x0E1621, chrome: 0x17212B, panel: 0x17212B, said: 0x22364C,
                line: 0x243447, ink: 0xEDF3FA, ink2: 0x8EA4BC, inkDim: 0x6A819A, accent: 0x4EA4F6, pixelShadow: 0x0A1018
            )
        case .nordicFrost:
            return curatedDark(
                classic: classic, ground: 0x161B24, chrome: 0x1E2532, panel: 0x222B3A, said: 0x293447,
                line: 0x2E3A4E, ink: 0xECEFF4, ink2: 0x9AA9BF, inkDim: 0x76879E, accent: 0x76C4E8, pixelShadow: 0x10141C
            )
        case .warmEspresso:
            return curatedDark(
                classic: classic, ground: 0x14110F, chrome: 0x1E1916, panel: 0x221C19, said: 0x2C2420,
                line: 0x352C27, ink: 0xF2ECE6, ink2: 0xAE9F93, inkDim: 0x887A6F, accent: 0xE8964A, pixelShadow: 0x0E0B0A
            )
        case .oledBlack:
            return curatedDark(
                classic: classic, ground: 0x000000, chrome: 0x0C0C0E, panel: 0x111114, said: 0x1A1A22,
                line: 0x23232A, ink: 0xF2F2F7, ink2: 0x9E9EA8, inkDim: 0x767680, accent: 0x8E70FF, pixelShadow: 0x1C1C22
            )
        }
    }

    /// Derives the complete token set from 4 user-chosen slots with strict WCAG AA contrast protection.
    public static func derive(dark: Bool, classic: Bool, custom: CustomPalette) -> ResolvedPalette {
        let seedFallback: ResolvedPalette = dark
            ? preset(dark: DarkPaletteID(rawValue: custom.base) ?? .midnightSlate, classic: classic)
            : preset(light: LightPaletteID(rawValue: custom.base) ?? .winterFrost, classic: classic)

        let rawAccent = PaletteColor(hexString: custom.accent) ?? PaletteColor(seedFallback.previewAccent)
        let ground = PaletteColor(hexString: custom.ground) ?? PaletteColor(seedFallback.ground)
        let chrome = PaletteColor(hexString: custom.chrome) ?? PaletteColor(seedFallback.chrome)
        let said = PaletteColor(hexString: custom.said) ?? PaletteColor(seedFallback.said)

        // Surface derivations per spec §1.4.
        let panel: PaletteColor
        if dark {
            let lifted = chrome.lightened(by: 0.035)
            panel = lifted.relativeLuminance > ground.relativeLuminance ? lifted : ground.lightened(by: 0.04)
        } else {
            let baseWhite = PaletteColor(0xFFFFFF)
            panel = baseWhite.blended(with: ground, fraction: 0.12)
        }

        let line = dark ? chrome.lightened(by: 0.12) : chrome.darkened(by: 0.10)
        let ring = dark ? chrome.lightened(by: 0.14) : chrome.darkened(by: 0.12)
        let raised = dark ? chrome.lightened(by: 0.06) : chrome.darkened(by: 0.04)
        let hover = dark ? chrome.lightened(by: 0.09) : chrome.darkened(by: 0.06)
        let deck = classic ? chrome : chrome.blended(with: ground, fraction: 0.25)
        let pixelShadow: PaletteColor = dark
            ? (ground.hex == 0x000000 ? PaletteColor(0x1C1C22) : ground.darkened(by: 0.20))
            : line.darkened(by: 0.12)

        // Derive readable inks guaranteed against both `panel` and `ground`: ink >= 7.0:1, ink2 >= 4.5:1, inkDim >= 3.5:1.
        let surfaces = [panel, ground]
        let (ink, ink2, inkDim) = deriveInks(preferLightText: dark, tintSource: ground, surfaces: surfaces)

        // Guard accent against both `panel` and `ground` to >= 4.5:1 WCAG AA.
        let (guardedAccent, clamped) = clampAccent(rawAccent, preferLight: dark, surfaces: surfaces)
        let onFill = bestOnFill(for: guardedAccent)
        let textContrast = minContrast(ink, against: surfaces)
        let accentContrast = minContrast(guardedAccent, against: surfaces)

        return ResolvedPalette(
            ground: ground.hex,
            terminalGround: dark ? 0x000000 : ground.hex,
            chrome: chrome.hex,
            panel: panel.hex,
            raised: raised.hex,
            hover: hover.hex,
            said: said.hex,
            line: line.hex,
            ring: ring.hex,
            deck: deck.hex,
            pixelShadow: pixelShadow.hex,
            ink: ink.hex,
            ink2: ink2.hex,
            inkDim: inkDim.hex,
            signal: guardedAccent.hex,
            busy: guardedAccent.hex,
            waiting: dark ? 0xFFB000 : 0xC27400,
            ok: dark ? 0x34C77B : 0x1E874B,
            failed: dark ? 0xFF5A36 : 0xD9381E,
            onFill: onFill.hex,
            accentWasClamped: clamped,
            textContrast: textContrast,
            accentContrast: accentContrast
        )
    }

    // MARK: - Private helpers

    private static func curatedLight(
        classic: Bool,
        ground: UInt32,
        chrome: UInt32,
        panel: UInt32,
        said: UInt32,
        line: UInt32,
        ink: UInt32,
        ink2: UInt32,
        inkDim: UInt32,
        accent: UInt32
    ) -> ResolvedPalette {
        let chromeRGB = PaletteColor(chrome)
        let lineRGB = PaletteColor(line)
        let groundRGB = PaletteColor(ground)
        let raised = chromeRGB.darkened(by: 0.04).hex
        let hover = chromeRGB.darkened(by: 0.06).hex
        let ring = lineRGB.darkened(by: 0.04).hex
        let deck = classic ? chrome : chromeRGB.blended(with: groundRGB, fraction: 0.20).hex
        let shadow = lineRGB.darkened(by: 0.12).hex
        return makeResolved(
            ground: ground, terminalGround: ground, chrome: chrome, panel: panel, raised: raised,
            hover: hover, said: said, line: line, ring: ring, deck: deck, pixelShadow: shadow,
            ink: ink, ink2: ink2, inkDim: inkDim, signal: accent, busy: accent,
            waiting: 0xC27400, ok: 0x1E874B, failed: 0xD9381E
        )
    }

    private static func curatedDark(
        classic: Bool,
        ground: UInt32,
        chrome: UInt32,
        panel: UInt32,
        said: UInt32,
        line: UInt32,
        ink: UInt32,
        ink2: UInt32,
        inkDim: UInt32,
        accent: UInt32,
        pixelShadow: UInt32
    ) -> ResolvedPalette {
        let chromeRGB = PaletteColor(chrome)
        let lineRGB = PaletteColor(line)
        let groundRGB = PaletteColor(ground)
        let raised = chromeRGB.lightened(by: 0.06).hex
        let hover = chromeRGB.lightened(by: 0.09).hex
        let ring = lineRGB.lightened(by: 0.06).hex
        let deck = classic ? chrome : chromeRGB.blended(with: groundRGB, fraction: 0.30).hex
        return makeResolved(
            ground: ground, terminalGround: 0x000000, chrome: chrome, panel: panel, raised: raised,
            hover: hover, said: said, line: line, ring: ring, deck: deck, pixelShadow: pixelShadow,
            ink: ink, ink2: ink2, inkDim: inkDim, signal: accent, busy: accent,
            waiting: 0xFFB000, ok: 0x34C77B, failed: 0xFF5A36
        )
    }

    private static func makeResolved(
        ground: UInt32,
        terminalGround: UInt32,
        chrome: UInt32,
        panel: UInt32,
        raised: UInt32,
        hover: UInt32,
        said: UInt32,
        line: UInt32,
        ring: UInt32,
        deck: UInt32,
        pixelShadow: UInt32,
        ink: UInt32,
        ink2: UInt32,
        inkDim: UInt32,
        signal: UInt32?,
        busy: UInt32?,
        waiting: UInt32,
        ok: UInt32,
        failed: UInt32
    ) -> ResolvedPalette {
        let surfaces = [PaletteColor(panel), PaletteColor(ground)]
        let effectiveAccent = PaletteColor(signal ?? 0x007AFF)
        let onFill = bestOnFill(for: effectiveAccent)
        return ResolvedPalette(
            ground: ground,
            terminalGround: terminalGround,
            chrome: chrome,
            panel: panel,
            raised: raised,
            hover: hover,
            said: said,
            line: line,
            ring: ring,
            deck: deck,
            pixelShadow: pixelShadow,
            ink: ink,
            ink2: ink2,
            inkDim: inkDim,
            signal: signal,
            busy: busy,
            waiting: waiting,
            ok: ok,
            failed: failed,
            onFill: onFill.hex,
            accentWasClamped: false,
            textContrast: minContrast(PaletteColor(ink), against: surfaces),
            accentContrast: minContrast(effectiveAccent, against: surfaces)
        )
    }

    private static func minContrast(_ fg: PaletteColor, against surfaces: [PaletteColor]) -> Double {
        surfaces.map { PaletteColor.contrastRatio(fg, $0) }.min() ?? 1.0
    }

    private static func bestOnFill(for accent: PaletteColor) -> PaletteColor {
        let white = PaletteColor(0xFFFFFF)
        let darkInk = PaletteColor(0x151B22)
        return PaletteColor.contrastRatio(white, accent) >= PaletteColor.contrastRatio(darkInk, accent) ? white : darkInk
    }

    private static func deriveInks(
        preferLightText: Bool,
        tintSource: PaletteColor,
        surfaces: [PaletteColor]
    ) -> (ink: PaletteColor, ink2: PaletteColor, inkDim: PaletteColor) {
        let hue = tintSource.hsl.h
        let subtleSat = min(0.16, tintSource.hsl.s * 0.45)

        // Pick whichever pole (white vs black) gives higher worst-case contrast across panel & ground.
        let whiteContrast = minContrast(PaletteColor(0xFFFFFF), against: surfaces)
        let blackContrast = minContrast(PaletteColor(0x000000), against: surfaces)
        let useLightText: Bool
        if preferLightText {
            useLightText = whiteContrast >= 7.0 || whiteContrast >= blackContrast
        } else {
            useLightText = !(blackContrast >= 7.0 || blackContrast >= whiteContrast)
        }

        let ink = tuneNeutral(hue: hue, sat: subtleSat * 0.6, startL: useLightText ? 0.94 : 0.13,
                              towardWhite: useLightText, target: 7.0, surfaces: surfaces)
        let ink2 = tuneNeutral(hue: hue, sat: subtleSat, startL: useLightText ? 0.69 : 0.36,
                               towardWhite: useLightText, target: 4.5, surfaces: surfaces)
        let inkDim = tuneNeutral(hue: hue, sat: subtleSat * 0.85, startL: useLightText ? 0.54 : 0.48,
                                 towardWhite: useLightText, target: 3.5, surfaces: surfaces)
        return (ink, ink2, inkDim)
    }

    private static func tuneNeutral(
        hue: Double,
        sat: Double,
        startL: Double,
        towardWhite: Bool,
        target: Double,
        surfaces: [PaletteColor]
    ) -> PaletteColor {
        let initial = PaletteColor(h: hue, s: sat, l: startL)
        if minContrast(initial, against: surfaces) >= target { return initial }
        var l = startL
        var best = initial
        var bestRatio = minContrast(initial, against: surfaces)
        for _ in 0..<40 {
            l = towardWhite ? min(1.0, l + 0.025) : max(0.0, l - 0.025)
            let s = (l > 0.92 || l < 0.08) ? 0.0 : sat
            let candidate = PaletteColor(h: hue, s: s, l: l)
            let ratio = minContrast(candidate, against: surfaces)
            if ratio > bestRatio {
                best = candidate
                bestRatio = ratio
            }
            if ratio >= target { return candidate }
        }
        return best
    }

    private static func clampAccent(
        _ accent: PaletteColor,
        preferLight: Bool,
        surfaces: [PaletteColor]
    ) -> (PaletteColor, Bool) {
        let target = 4.5
        if minContrast(accent, against: surfaces) >= target {
            return (accent, false)
        }

        let (h, s, l0) = accent.hsl
        let avgLum = surfaces.map(\.relativeLuminance).reduce(0, +) / Double(max(1, surfaces.count))
        let primaryDirLighter = avgLum < 0.35 ? true : (avgLum > 0.65 ? false : preferLight)

        func search(lighter: Bool) -> (PaletteColor, Double) {
            var best = accent
            var bestRatio = minContrast(accent, against: surfaces)
            var lo = lighter ? l0 : 0.0
            var hi = lighter ? 1.0 : l0
            // First test extreme pole so we know if target is reachable in this direction.
            let pole = PaletteColor(h: h, s: min(s, 0.9), l: lighter ? 0.98 : 0.04)
            let poleRatio = minContrast(pole, against: surfaces)
            if poleRatio > bestRatio {
                best = pole
                bestRatio = poleRatio
            }
            // Binary-style step search preserving maximum saturation & hue closest to user's input.
            for step in 1...48 {
                let frac = Double(step) / 48.0
                let candL = lighter ? (l0 + (0.98 - l0) * frac) : (l0 * (1.0 - frac))
                let cand = PaletteColor(h: h, s: s, l: candL)
                let ratio = minContrast(cand, against: surfaces)
                if ratio >= target {
                    // Refine between previous step and this step.
                    lo = lighter ? (l0 + (0.98 - l0) * Double(step - 1) / 48.0) : candL
                    hi = lighter ? candL : (l0 * (1.0 - Double(step - 1) / 48.0))
                    var refined = cand
                    for _ in 0..<8 {
                        let mid = (lo + hi) * 0.5
                        let midColor = PaletteColor(h: h, s: s, l: mid)
                        if minContrast(midColor, against: surfaces) >= target {
                            refined = midColor
                            if lighter { hi = mid } else { lo = mid }
                        } else {
                            if lighter { lo = mid } else { hi = mid }
                        }
                    }
                    return (refined, minContrast(refined, against: surfaces))
                }
                if ratio > bestRatio {
                    best = cand
                    bestRatio = ratio
                }
            }
            return (best, bestRatio)
        }

        let first = search(lighter: primaryDirLighter)
        if first.1 >= target { return (first.0, true) }
        let second = search(lighter: !primaryDirLighter)
        if second.1 > first.1 { return (second.0, true) }
        return (first.0, true)
    }
}

/// Persistence helpers for Light/Dark color palettes and live update notification.
public enum PaletteStore {
    public static let changed = Notification.Name("AgentSwitchPaletteChanged")

    public static func loadLightID(from defaults: UserDefaults = .standard) -> LightPaletteID {
        guard let raw = defaults.string(forKey: LightPaletteID.key), let id = LightPaletteID(rawValue: raw) else {
            return .default
        }
        return id
    }

    public static func loadDarkID(from defaults: UserDefaults = .standard) -> DarkPaletteID {
        guard let raw = defaults.string(forKey: DarkPaletteID.key), let id = DarkPaletteID(rawValue: raw) else {
            return .default
        }
        return id
    }

    public static func setLightID(_ id: LightPaletteID, defaults: UserDefaults = .standard) {
        defaults.set(id.rawValue, forKey: LightPaletteID.key)
        if defaults === UserDefaults.standard { PaletteCache.shared.forget() }
    }

    public static func setDarkID(_ id: DarkPaletteID, defaults: UserDefaults = .standard) {
        defaults.set(id.rawValue, forKey: DarkPaletteID.key)
        if defaults === UserDefaults.standard { PaletteCache.shared.forget() }
    }

    /// Lightweight stamp string capturing all active palette & holiday inputs for SwiftUI redraws & cell cache keys.
    public static func stamp(from defaults: UserDefaults = .standard) -> String {
        let light = loadLightID(from: defaults).rawValue
        let dark = loadDarkID(from: defaults).rawValue
        let customL = defaults.string(forKey: CustomPalette.lightKey) ?? ""
        let customD = defaults.string(forKey: CustomPalette.darkKey) ?? ""
        let holiday = HolidaySchedule.loadActive(from: defaults).rawValue
        let decorOnly = HolidaySchedule.isDecorationsOnly(in: defaults) ? "1" : "0"
        return "\(light)|\(dark)|\(customL)|\(customD)|\(holiday)|\(decorOnly)"
    }
}

/// Thread-safe in-memory cache of pre-resolved palettes across all 4 `(classic, dark)` combinations so dynamic
/// `NSColor` draw closures never hit `UserDefaults`, JSON decoding, or WCAG math on every frame.
public final class PaletteCache: @unchecked Sendable {
    public struct Snapshot: Equatable, Sendable {
        public let lightID: LightPaletteID
        public let darkID: DarkPaletteID
        public let activeHoliday: HolidayTheme
        public let decorationsOnly: Bool
        public let classicLight: ResolvedPalette
        public let classicDark: ResolvedPalette
        public let pixelLight: ResolvedPalette
        public let pixelDark: ResolvedPalette
        public let stamp: String

        public func resolved(classic: Bool, dark: Bool) -> ResolvedPalette {
            switch (classic, dark) {
            case (true, false): return classicLight
            case (true, true): return classicDark
            case (false, false): return pixelLight
            case (false, true): return pixelDark
            }
        }
    }

    public static let shared = PaletteCache()

    private let lock = NSLock()
    private let defaults: UserDefaults
    private let center: NotificationCenter
    private let loader: (UserDefaults) -> Snapshot
    private var kept: Snapshot?
    private var observers: [NSObjectProtocol] = []

    init(
        defaults: UserDefaults = .standard,
        center: NotificationCenter = .default,
        loader: @escaping (UserDefaults) -> Snapshot = PaletteCache.loadSnapshot
    ) {
        self.defaults = defaults
        self.center = center
        self.loader = loader
        let names: [Notification.Name] = [
            UserDefaults.didChangeNotification,
            AppTheme.changed,
            PaletteStore.changed,
            HolidayTheme.changed,
        ]
        observers = names.map { name in
            center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                self?.forget()
            }
        }
    }

    deinit {
        for observer in observers { center.removeObserver(observer) }
    }

    public var snapshot: Snapshot {
        lock.lock(); defer { lock.unlock() }
        if let kept { return kept }
        let built = loader(defaults)
        kept = built
        return built
    }

    public func resolved(classic: Bool, dark: Bool) -> ResolvedPalette {
        snapshot.resolved(classic: classic, dark: dark)
    }

    public func forget() {
        lock.lock()
        kept = nil
        lock.unlock()
    }

    public static func loadSnapshot(from defaults: UserDefaults = .standard) -> Snapshot {
        let lightID = PaletteStore.loadLightID(from: defaults)
        let darkID = PaletteStore.loadDarkID(from: defaults)
        let customLight = CustomPalette.load(dark: false, from: defaults)
        let customDark = CustomPalette.load(dark: true, from: defaults)
        let activeHoliday = HolidaySchedule.loadActive(from: defaults)
        let decorationsOnly = HolidaySchedule.isDecorationsOnly(in: defaults)
        return Snapshot(
            lightID: lightID,
            darkID: darkID,
            activeHoliday: activeHoliday,
            decorationsOnly: decorationsOnly,
            classicLight: PaletteResolver.resolve(
                classic: true, dark: false, lightID: lightID, darkID: darkID,
                customLight: customLight, customDark: customDark,
                activeHoliday: activeHoliday, decorationsOnly: decorationsOnly
            ),
            classicDark: PaletteResolver.resolve(
                classic: true, dark: true, lightID: lightID, darkID: darkID,
                customLight: customLight, customDark: customDark,
                activeHoliday: activeHoliday, decorationsOnly: decorationsOnly
            ),
            pixelLight: PaletteResolver.resolve(
                classic: false, dark: false, lightID: lightID, darkID: darkID,
                customLight: customLight, customDark: customDark,
                activeHoliday: activeHoliday, decorationsOnly: decorationsOnly
            ),
            pixelDark: PaletteResolver.resolve(
                classic: false, dark: true, lightID: lightID, darkID: darkID,
                customLight: customLight, customDark: customDark,
                activeHoliday: activeHoliday, decorationsOnly: decorationsOnly
            ),
            stamp: PaletteStore.stamp(from: defaults)
        )
    }
}
