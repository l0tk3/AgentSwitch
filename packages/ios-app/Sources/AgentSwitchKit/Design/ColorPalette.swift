import Foundation

// Cross-platform color palette system (`#5564`):
// - Independent Light (6 curated + Custom) and Dark (6 curated + Custom) color palettes
// - Telegram-style 4-slot CustomPalette (`accent`, `ground`, `chrome`, `said`) with JSON persistence
// - Pure token derivation & WCAG AA contrast guard (`ink` >= 7.0:1, `ink2` >= 4.5:1, `inkDim` >= 3.5:1, `accent` >= 4.5:1)
// - Holiday palette precedence (`activeHoliday != .none && !decorationsOnly` overrides colors; `decorationsOnly` preserves user palette)
// - Raw terminal canvas & ANSI colors stay completely outside this system.

/// Pure sRGB 24-bit color value with HSL transforms and WCAG 2.1 contrast math.
public struct RGBColor: Hashable, Sendable {
    public let r: UInt8
    public let g: UInt8
    public let b: UInt8

    public init(r: UInt8, g: UInt8, b: UInt8) {
        self.r = r
        self.g = g
        self.b = b
    }

    public init(hex: UInt32) {
        r = UInt8((hex >> 16) & 0xFF)
        g = UInt8((hex >> 8) & 0xFF)
        b = UInt8(hex & 0xFF)
    }

    public init(r: Double, g: Double, b: Double) {
        func byte(_ v: Double) -> UInt8 {
            UInt8((min(1, max(0, v)) * 255).rounded())
        }
        self.r = byte(r)
        self.g = byte(g)
        self.b = byte(b)
    }

    public init?(hexString: String) {
        let trimmed = hexString.trimmingCharacters(in: .whitespacesAndNewlines)
        let raw = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
        guard raw.count == 6, let value = UInt32(raw, radix: 16) else { return nil }
        self.init(hex: value)
    }

    public var hex: UInt32 {
        (UInt32(r) << 16) | (UInt32(g) << 8) | UInt32(b)
    }

    public var hexString: String {
        String(format: "#%02X%02X%02X", r, g, b)
    }

    public var rDouble: Double { Double(r) / 255.0 }
    public var gDouble: Double { Double(g) / 255.0 }
    public var bDouble: Double { Double(b) / 255.0 }

    /// WCAG 2.1 relative luminance in `[0, 1]`.
    public var relativeLuminance: Double {
        func linear(_ c: Double) -> Double {
            c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(rDouble) + 0.7152 * linear(gDouble) + 0.0722 * linear(bDouble)
    }

    /// WCAG 2.1 contrast ratio in `[1, 21]`.
    public static func contrastRatio(_ fg: RGBColor, _ bg: RGBColor) -> Double {
        let l1 = max(fg.relativeLuminance, bg.relativeLuminance)
        let l2 = min(fg.relativeLuminance, bg.relativeLuminance)
        return (l1 + 0.05) / (l2 + 0.05)
    }

    /// Linear blend toward `other` (`0` = self, `1` = other).
    public func blended(toward other: RGBColor, fraction: Double) -> RGBColor {
        let t = min(1, max(0, fraction))
        return RGBColor(
            r: rDouble + (other.rDouble - rDouble) * t,
            g: gDouble + (other.gDouble - gDouble) * t,
            b: bDouble + (other.bDouble - bDouble) * t
        )
    }

    /// Converts sRGB to HSL (`h` in `[0, 360)`, `s` and `l` in `[0, 1]`).
    public func toHSL() -> (h: Double, s: Double, l: Double) {
        let rr = rDouble, gg = gDouble, bb = bDouble
        let maxV = max(rr, gg, bb)
        let minV = min(rr, gg, bb)
        let delta = maxV - minV
        let l = (maxV + minV) * 0.5
        guard delta > 1e-6 else { return (0, 0, l) }
        let s = l > 0.5 ? delta / (2.0 - maxV - minV) : delta / (maxV + minV)
        var h: Double
        if maxV == rr {
            h = (gg - bb) / delta + (gg < bb ? 6 : 0)
        } else if maxV == gg {
            h = (bb - rr) / delta + 2
        } else {
            h = (rr - gg) / delta + 4
        }
        h *= 60
        if h >= 360 { h -= 360 }
        return (h, min(1, max(0, s)), min(1, max(0, l)))
    }

    /// Converts HSL (`h` in `[0, 360)`, `s` and `l` in `[0, 1]`) back to sRGB.
    public static func fromHSL(h: Double, s: Double, l: Double) -> RGBColor {
        let hh = ((h.truncatingRemainder(dividingBy: 360)) + 360).truncatingRemainder(dividingBy: 360)
        let ss = min(1, max(0, s))
        let ll = min(1, max(0, l))
        guard ss > 1e-6 else { return RGBColor(r: ll, g: ll, b: ll) }
        let c = (1.0 - abs(2.0 * ll - 1.0)) * ss
        let x = c * (1.0 - abs((hh / 60.0).truncatingRemainder(dividingBy: 2.0) - 1.0))
        let m = ll - c * 0.5
        let (r1, g1, b1): (Double, Double, Double) = switch hh {
        case 0..<60: (c, x, 0)
        case 60..<120: (x, c, 0)
        case 120..<180: (0, c, x)
        case 180..<240: (0, x, c)
        case 240..<300: (x, 0, c)
        default: (c, 0, x)
        }
        return RGBColor(r: r1 + m, g: g1 + m, b: b1 + m)
    }

    /// Adjusts HSL lightness by `delta` (positive lightens, negative darkens).
    public func shiftedLightness(_ delta: Double) -> RGBColor {
        let hsl = toHSL()
        return Self.fromHSL(h: hsl.h, s: hsl.s, l: min(1, max(0, hsl.l + delta)))
    }

    /// Returns `#FFFFFF` or `#151B22` — whichever yields higher WCAG contrast on `self`.
    public var bestOnFill: RGBColor {
        let light = RGBColor(hex: 0xFFFFFF)
        let dark = RGBColor(hex: 0x151B22)
        return Self.contrastRatio(light, self) >= Self.contrastRatio(dark, self) ? light : dark
    }
}

/// Curated Light mode color palettes (`palette.light`, `#5564`).
public enum LightPalettePreset: String, CaseIterable, Codable, Sendable, Identifiable {
    case `default`
    case winterFrost
    case warmPaper
    case matchaMist
    case lavenderCloud
    case roseQuartz
    case custom

    public static let key = "palette.light"

    public static let curatedCases: [LightPalettePreset] = [
        .default, .winterFrost, .warmPaper, .matchaMist, .lavenderCloud, .roseQuartz,
    ]

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .default: "Default"
        case .winterFrost: "Winter Frost"
        case .warmPaper: "Warm Paper"
        case .matchaMist: "Matcha Mist"
        case .lavenderCloud: "Lavender Cloud"
        case .roseQuartz: "Rose Quartz"
        case .custom: "Custom"
        }
    }

    public var shortLabel: String {
        switch self {
        case .default: "Default"
        case .winterFrost: "Winter"
        case .warmPaper: "Warm"
        case .matchaMist: "Matcha"
        case .lavenderCloud: "Lavender"
        case .roseQuartz: "Rose"
        case .custom: "Custom"
        }
    }

    public static func load(_ raw: String?) -> LightPalettePreset {
        raw.flatMap(LightPalettePreset.init(rawValue:)) ?? .default
    }

    public static func load(from defaults: UserDefaults = .standard) -> LightPalettePreset {
        load(defaults.string(forKey: key))
    }
}

/// Curated Dark mode color palettes (`palette.dark`, `#5564`).
public enum DarkPalettePreset: String, CaseIterable, Codable, Sendable, Identifiable {
    case `default`
    case pineNight
    case midnightSlate
    case nordicFrost
    case warmEspresso
    case oledBlack
    case custom

    public static let key = "palette.dark"

    public static let curatedCases: [DarkPalettePreset] = [
        .default, .pineNight, .midnightSlate, .nordicFrost, .warmEspresso, .oledBlack,
    ]

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .default: "Default"
        case .pineNight: "Pine Night"
        case .midnightSlate: "Midnight Slate"
        case .nordicFrost: "Nordic Frost"
        case .warmEspresso: "Warm Espresso"
        case .oledBlack: "OLED Black"
        case .custom: "Custom"
        }
    }

    public var shortLabel: String {
        switch self {
        case .default: "Default"
        case .pineNight: "Pine"
        case .midnightSlate: "Midnight"
        case .nordicFrost: "Nordic"
        case .warmEspresso: "Warm"
        case .oledBlack: "OLED"
        case .custom: "Custom"
        }
    }

    public static func load(_ raw: String?) -> DarkPalettePreset {
        raw.flatMap(DarkPalettePreset.init(rawValue:)) ?? .default
    }

    public static func load(from defaults: UserDefaults = .standard) -> DarkPalettePreset {
        load(defaults.string(forKey: key))
    }
}

/// Telegram-style 4-slot custom palette persisted as JSON under `palette.custom.light` / `palette.custom.dark`.
public struct CustomPalette: Codable, Equatable, Hashable, Sendable {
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

    public var accentRGB: RGBColor? { RGBColor(hexString: accent) }
    public var groundRGB: RGBColor? { RGBColor(hexString: ground) }
    public var chromeRGB: RGBColor? { RGBColor(hexString: chrome) }
    public var saidRGB: RGBColor? { RGBColor(hexString: said) }

    public static func seed(light preset: LightPalettePreset) -> CustomPalette {
        let basePreset: LightPalettePreset = preset == .custom ? .winterFrost : preset
        let resolved = ResolvedPalette.preset(light: basePreset, look: .classic)
        return CustomPalette(
            base: basePreset.rawValue,
            accent: resolved.signal.hexString,
            ground: resolved.ground.hexString,
            chrome: resolved.chrome.hexString,
            said: resolved.said.hexString
        )
    }

    public static func seed(dark preset: DarkPalettePreset) -> CustomPalette {
        let basePreset: DarkPalettePreset = preset == .custom ? .midnightSlate : preset
        let resolved = ResolvedPalette.preset(dark: basePreset, look: .classic)
        return CustomPalette(
            base: basePreset.rawValue,
            accent: resolved.signal.hexString,
            ground: resolved.ground.hexString,
            chrome: resolved.chrome.hexString,
            said: resolved.said.hexString
        )
    }

    public static func decodeJSON(_ json: String?) -> CustomPalette? {
        guard let json, !json.isEmpty, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(CustomPalette.self, from: data)
    }

    public func encodeJSON() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self), let string = String(data: data, encoding: .utf8) else { return "" }
        return string
    }

    public static func load(dark: Bool, defaults: UserDefaults = .standard) -> CustomPalette {
        let key = dark ? darkKey : lightKey
        if let decoded = decodeJSON(defaults.string(forKey: key)) {
            return decoded
        }
        return dark ? seed(dark: .midnightSlate) : seed(light: .winterFrost)
    }

    public static func save(_ palette: CustomPalette, dark: Bool, defaults: UserDefaults = .standard) {
        let key = dark ? darkKey : lightKey
        defaults.set(palette.encodeJSON(), forKey: key)
    }

    /// Curated quick accent swatches for the Telegram-style Custom Palette Editor.
    public static let lightAccentSwatches: [RGBColor] = [
        RGBColor(hex: 0x007AFF), RGBColor(hex: 0x1D6CE0), RGBColor(hex: 0xC82834), RGBColor(hex: 0x1E824C),
        RGBColor(hex: 0x6D4AFF), RGBColor(hex: 0xC2562A), RGBColor(hex: 0x0E8A9C), RGBColor(hex: 0xE0106E),
    ]

    public static let darkAccentSwatches: [RGBColor] = [
        RGBColor(hex: 0x0A84FF), RGBColor(hex: 0x4EA4F6), RGBColor(hex: 0x34C77B), RGBColor(hex: 0xE5484D),
        RGBColor(hex: 0x8E70FF), RGBColor(hex: 0xE8964A), RGBColor(hex: 0x76C4E8), RGBColor(hex: 0xFF2E88),
    ]
}

/// Complete resolved flat token set driving `Theme.*` across Classic and Pixel looks.
public struct ResolvedPalette: Equatable, Sendable {
    public let ground: RGBColor
    public let chrome: RGBColor
    public let panel: RGBColor
    public let deck: RGBColor
    public let raised: RGBColor
    public let said: RGBColor
    public let line: RGBColor
    public let pixelShadow: RGBColor
    public let ink: RGBColor
    public let ink2: RGBColor
    public let inkDim: RGBColor
    public let signal: RGBColor
    public let busy: RGBColor
    public let waiting: RGBColor
    public let done: RGBColor
    public let failed: RGBColor
    public let fill: RGBColor
    public let onFill: RGBColor
    /// True when the user's custom accent had to be lightened/darkened to satisfy WCAG AA (4.5:1).
    public let accentClamped: Bool

    public var textContrast: Double {
        min(RGBColor.contrastRatio(ink, panel), RGBColor.contrastRatio(ink, ground))
    }

    public var accentContrast: Double {
        min(RGBColor.contrastRatio(signal, panel), RGBColor.contrastRatio(signal, ground))
    }

    // MARK: - Resolution Precedence (spec §1.5)

    /// Resolves the active palette for `(dark, look)`:
    /// 1) If `activeHoliday != .none && !decorationsOnly`: apply the active holiday palette.
    /// 2) Otherwise: apply the independent `lightPreset` (`!dark`) or `darkPreset` (`dark`), deriving custom tokens if `.custom`.
    public static func resolve(
        dark: Bool,
        look: InterfaceLook,
        lightPreset: LightPalettePreset,
        darkPreset: DarkPalettePreset,
        customLight: CustomPalette? = nil,
        customDark: CustomPalette? = nil,
        activeHoliday: HolidayTheme,
        decorationsOnly: Bool
    ) -> ResolvedPalette {
        if !decorationsOnly {
            switch activeHoliday {
            case .christmas:
                return christmas(dark: dark, look: look)
            case .newYear:
                return newYear(dark: dark, look: look)
            case .none:
                break
            }
        }
        if dark {
            if darkPreset == .custom {
                return derive(custom: customDark ?? .seed(dark: .midnightSlate), dark: true, look: look)
            }
            return preset(dark: darkPreset, look: look)
        } else {
            if lightPreset == .custom {
                return derive(custom: customLight ?? .seed(light: .winterFrost), dark: false, look: look)
            }
            return preset(light: lightPreset, look: look)
        }
    }

    /// Stable string fingerprint of all palette/holiday UserDefaults keys for caching and SwiftUI observation.
    public static func preferenceSignature(defaults: UserDefaults = .standard) -> String {
        let look = InterfaceLook.load(defaults.string(forKey: InterfaceLook.key)).rawValue
        let light = LightPalettePreset.load(from: defaults).rawValue
        let dark = DarkPalettePreset.load(from: defaults).rawValue
        let customL = defaults.string(forKey: CustomPalette.lightKey) ?? ""
        let customD = defaults.string(forKey: CustomPalette.darkKey) ?? ""
        let holiday = HolidayTheme.currentActive(defaults: defaults).rawValue
        let decoOnly = HolidayTheme.isDecorationsOnly(defaults: defaults) ? "1" : "0"
        return "\(look)|\(light)|\(dark)|\(customL)|\(customD)|\(holiday)|\(decoOnly)"
    }

    private struct CacheKey: Hashable {
        let dark: Bool
        let look: InterfaceLook
        let signature: String
    }

    private final class Cache: @unchecked Sendable {
        static let shared = Cache()
        private let lock = NSLock()
        private var entries: [CacheKey: ResolvedPalette] = [:]

        func get(_ key: CacheKey, build: () -> ResolvedPalette) -> ResolvedPalette {
            lock.lock()
            if let hit = entries[key] {
                lock.unlock()
                return hit
            }
            lock.unlock()
            let built = build()
            lock.lock()
            if entries.count > 24 { entries.removeAll(keepingCapacity: true) }
            entries[key] = built
            lock.unlock()
            return built
        }
    }

    /// Reads the effective resolved palette for `(dark, look)` from `defaults` with an in-memory cache.
    public static func current(
        dark: Bool,
        look: InterfaceLook = .current,
        defaults: UserDefaults = .standard
    ) -> ResolvedPalette {
        let sig = preferenceSignature(defaults: defaults)
        return Cache.shared.get(CacheKey(dark: dark, look: look, signature: sig)) {
            let lightPreset = LightPalettePreset.load(from: defaults)
            let darkPreset = DarkPalettePreset.load(from: defaults)
            let customL = lightPreset == .custom ? CustomPalette.load(dark: false, defaults: defaults) : nil
            let customD = darkPreset == .custom ? CustomPalette.load(dark: true, defaults: defaults) : nil
            let holiday = HolidayTheme.currentActive(defaults: defaults)
            let decoOnly = HolidayTheme.isDecorationsOnly(defaults: defaults)
            return resolve(
                dark: dark,
                look: look,
                lightPreset: lightPreset,
                darkPreset: darkPreset,
                customLight: customL,
                customDark: customD,
                activeHoliday: holiday,
                decorationsOnly: decoOnly
            )
        }
    }

    // MARK: - Curated Light Presets (spec §1.3)

    public static func preset(light: LightPalettePreset, look: InterfaceLook) -> ResolvedPalette {
        switch light {
        case .default, .custom:
            if look.isClassic {
                return ResolvedPalette(
                    ground: RGBColor(hex: 0xF2F2F7), chrome: RGBColor(hex: 0xF1F2F6), panel: RGBColor(hex: 0xFFFFFF),
                    deck: RGBColor(hex: 0xFFFFFF), raised: RGBColor(hex: 0xE9E9EB), said: RGBColor(hex: 0xE5EEF9),
                    line: RGBColor(hex: 0xDCDCE0), pixelShadow: RGBColor(hex: 0xCFC9BC),
                    ink: RGBColor(hex: 0x1D1D1F), ink2: RGBColor(hex: 0x4A4A4F), inkDim: RGBColor(hex: 0x6E6E73),
                    signal: RGBColor(hex: 0x007AFF), busy: RGBColor(hex: 0x007AFF),
                    waiting: RGBColor(hex: 0xFF9500), done: RGBColor(hex: 0x34C759), failed: RGBColor(hex: 0xFF3B30),
                    fill: RGBColor(hex: 0x007AFF), onFill: RGBColor(hex: 0xFFFFFF), accentClamped: false
                )
            } else {
                return ResolvedPalette(
                    ground: RGBColor(hex: 0xFAF9F6), chrome: RGBColor(hex: 0xF3F1EC), panel: RGBColor(hex: 0xF3F1EC),
                    deck: RGBColor(hex: 0xF2F0EB), raised: RGBColor(hex: 0xEAE7E0), said: RGBColor(hex: 0xEDEAE3),
                    line: RGBColor(hex: 0xDCD8CF), pixelShadow: RGBColor(hex: 0xCFC9BC),
                    ink: RGBColor(hex: 0x151413), ink2: RGBColor(hex: 0x524E48), inkDim: RGBColor(hex: 0x6E6960),
                    signal: RGBColor(hex: 0xE0106E), busy: RGBColor(hex: 0x0086A8),
                    waiting: RGBColor(hex: 0xC27400), done: RGBColor(hex: 0x3F8F00), failed: RGBColor(hex: 0xD7261B),
                    fill: RGBColor(hex: 0x151413), onFill: RGBColor(hex: 0xFAF9F6), accentClamped: false
                )
            }

        case .winterFrost:
            return curatedLight(
                ground: 0xF5F8FC, chrome: 0xEBF1F8, panel: 0xFFFFFF, said: 0xE8EFF7, line: 0xCFDCE9,
                raisedClassic: 0xE2EAF3, raisedPixel: 0xDFE8F2, pixelPanel: 0xF9FBFD, pixelShadow: 0xBBC9DA,
                ink: 0x17202A, ink2: 0x485869, inkDim: 0x6B7D90, accent: 0x1D6CE0, look: look
            )

        case .warmPaper:
            return curatedLight(
                ground: 0xFBF8F3, chrome: 0xF3EDE2, panel: 0xFFFDF9, said: 0xEFE7DA, line: 0xE4DACB,
                raisedClassic: 0xEAE1D3, raisedPixel: 0xE8DFCF, pixelPanel: 0xFAF6EE, pixelShadow: 0xCFC2AE,
                ink: 0x241E18, ink2: 0x5C5145, inkDim: 0x7C7062, accent: 0xC2562A, look: look
            )

        case .matchaMist:
            return curatedLight(
                ground: 0xF4F8F4, chrome: 0xE8F0E8, panel: 0xFFFFFF, said: 0xE5EFE7, line: 0xCEDDD0,
                raisedClassic: 0xDFEBDF, raisedPixel: 0xDCE8DD, pixelPanel: 0xF8FBF8, pixelShadow: 0xB8CCB9,
                ink: 0x17241B, ink2: 0x4A5E50, inkDim: 0x6A7E70, accent: 0x1E824C, look: look
            )

        case .lavenderCloud:
            return curatedLight(
                ground: 0xF7F5FC, chrome: 0xEEEAF8, panel: 0xFFFFFF, said: 0xEBE5F7, line: 0xDBD4EE,
                raisedClassic: 0xE5DFF5, raisedPixel: 0xE2DBF3, pixelPanel: 0xFAF9FD, pixelShadow: 0xC5BBE0,
                ink: 0x1E1A2B, ink2: 0x554E6B, inkDim: 0x736C8A, accent: 0x6D4AFF, look: look
            )

        case .roseQuartz:
            return curatedLight(
                ground: 0xFBF6F7, chrome: 0xF4E9EC, panel: 0xFFFFFF, said: 0xF4E7EA, line: 0xE8D3D8,
                raisedClassic: 0xEEDCE1, raisedPixel: 0xECD9DF, pixelPanel: 0xFDF9FA, pixelShadow: 0xD5BBC2,
                ink: 0x26181C, ink2: 0x644A52, inkDim: 0x826770, accent: 0xC82848, look: look
            )
        }
    }

    private static func curatedLight(
        ground: UInt32, chrome: UInt32, panel: UInt32, said: UInt32, line: UInt32,
        raisedClassic: UInt32, raisedPixel: UInt32, pixelPanel: UInt32, pixelShadow: UInt32,
        ink: UInt32, ink2: UInt32, inkDim: UInt32, accent: UInt32, look: InterfaceLook
    ) -> ResolvedPalette {
        let g = RGBColor(hex: ground), ch = RGBColor(hex: chrome), p = RGBColor(hex: panel)
        let s = RGBColor(hex: said), l = RGBColor(hex: line), sig = RGBColor(hex: accent)
        let i = RGBColor(hex: ink), i2 = RGBColor(hex: ink2), id = RGBColor(hex: inkDim)
        if look.isClassic {
            return ResolvedPalette(
                ground: g, chrome: ch, panel: p, deck: p, raised: RGBColor(hex: raisedClassic), said: s,
                line: l, pixelShadow: RGBColor(hex: pixelShadow),
                ink: i, ink2: i2, inkDim: id,
                signal: sig, busy: sig,
                waiting: RGBColor(hex: 0xC47F00), done: RGBColor(hex: 0x1E874B), failed: RGBColor(hex: 0xD9381E),
                fill: sig, onFill: sig.bestOnFill, accentClamped: false
            )
        } else {
            return ResolvedPalette(
                ground: g, chrome: ch, panel: RGBColor(hex: pixelPanel), deck: ch, raised: RGBColor(hex: raisedPixel), said: s,
                line: l, pixelShadow: RGBColor(hex: pixelShadow),
                ink: i, ink2: i2, inkDim: id,
                signal: sig, busy: RGBColor(hex: 0x0086A8),
                waiting: RGBColor(hex: 0xB87000), done: RGBColor(hex: 0x1E874B), failed: RGBColor(hex: 0xD7261B),
                fill: i, onFill: g, accentClamped: false
            )
        }
    }

    // MARK: - Curated Dark Presets (spec §1.3)

    public static func preset(dark: DarkPalettePreset, look: InterfaceLook) -> ResolvedPalette {
        switch dark {
        case .default, .custom:
            if look.isClassic {
                return ResolvedPalette(
                    ground: RGBColor(hex: 0x000000), chrome: RGBColor(hex: 0x191A1E), panel: RGBColor(hex: 0x1C1C1E),
                    deck: RGBColor(hex: 0x1C1C1E), raised: RGBColor(hex: 0x2C2C2E), said: RGBColor(hex: 0x182433),
                    line: RGBColor(hex: 0x38383A), pixelShadow: RGBColor(hex: 0x2C2A28),
                    ink: RGBColor(hex: 0xF2F2F7), ink2: RGBColor(hex: 0xA2A2A8), inkDim: RGBColor(hex: 0x6C6C72),
                    signal: RGBColor(hex: 0x0A84FF), busy: RGBColor(hex: 0x0A84FF),
                    waiting: RGBColor(hex: 0xFF9F0A), done: RGBColor(hex: 0x30D158), failed: RGBColor(hex: 0xFF453A),
                    fill: RGBColor(hex: 0x0A84FF), onFill: RGBColor(hex: 0xFFFFFF), accentClamped: false
                )
            } else {
                return ResolvedPalette(
                    ground: RGBColor(hex: 0x000000), chrome: RGBColor(hex: 0x121212), panel: RGBColor(hex: 0x121212),
                    deck: RGBColor(hex: 0x141414), raised: RGBColor(hex: 0x1F1F1F), said: RGBColor(hex: 0x151515),
                    line: RGBColor(hex: 0x262524), pixelShadow: RGBColor(hex: 0x2C2A28),
                    ink: RGBColor(hex: 0xECEAE4), ink2: RGBColor(hex: 0xACA9A2), inkDim: RGBColor(hex: 0x7E7B75),
                    signal: RGBColor(hex: 0xFF2E88), busy: RGBColor(hex: 0x2EE6FF),
                    waiting: RGBColor(hex: 0xFFB000), done: RGBColor(hex: 0x9BE22D), failed: RGBColor(hex: 0xFF4A3D),
                    fill: RGBColor(hex: 0xECEAE4), onFill: RGBColor(hex: 0x000000), accentClamped: false
                )
            }

        case .pineNight:
            return curatedDark(
                ground: 0x0B110E, chrome: 0x131C17, panel: 0x15201A, said: 0x1A2821, line: 0x25342C,
                raised: 0x1C2B23, pixelShadow: 0x0D1510,
                ink: 0xEEF2EE, ink2: 0xA0B2A6, inkDim: 0x73877A, accent: 0x34C77B, look: look
            )

        case .midnightSlate:
            return curatedDark(
                ground: 0x0E1621, chrome: 0x17212B, panel: 0x17212B, said: 0x22364C, line: 0x243447,
                raised: 0x1F2E3E, pixelShadow: 0x0A1018,
                ink: 0xEDF3FA, ink2: 0x8EA4BC, inkDim: 0x6A819A, accent: 0x4EA4F6, look: look
            )

        case .nordicFrost:
            return curatedDark(
                ground: 0x161B24, chrome: 0x1E2532, panel: 0x222B3A, said: 0x293447, line: 0x2E3A4E,
                raised: 0x2A3548, pixelShadow: 0x10141C,
                ink: 0xECEFF4, ink2: 0x9AA9BF, inkDim: 0x76879E, accent: 0x76C4E8, look: look
            )

        case .warmEspresso:
            return curatedDark(
                ground: 0x14110F, chrome: 0x1E1916, panel: 0x221C19, said: 0x2C2420, line: 0x352C27,
                raised: 0x2B241F, pixelShadow: 0x0E0B0A,
                ink: 0xF2ECE6, ink2: 0xAE9F93, inkDim: 0x887A6F, accent: 0xE8964A, look: look
            )

        case .oledBlack:
            return curatedDark(
                ground: 0x000000, chrome: 0x0C0C0E, panel: 0x111114, said: 0x1A1A22, line: 0x23232A,
                raised: 0x1A1A20, pixelShadow: 0x1C1C22,
                ink: 0xF2F2F7, ink2: 0x9E9EA8, inkDim: 0x767680, accent: 0x8E70FF, look: look
            )
        }
    }

    private static func curatedDark(
        ground: UInt32, chrome: UInt32, panel: UInt32, said: UInt32, line: UInt32,
        raised: UInt32, pixelShadow: UInt32,
        ink: UInt32, ink2: UInt32, inkDim: UInt32, accent: UInt32, look: InterfaceLook
    ) -> ResolvedPalette {
        let g = RGBColor(hex: ground), ch = RGBColor(hex: chrome), p = RGBColor(hex: panel)
        let s = RGBColor(hex: said), l = RGBColor(hex: line), r = RGBColor(hex: raised)
        let ps = RGBColor(hex: pixelShadow), sig = RGBColor(hex: accent)
        let i = RGBColor(hex: ink), i2 = RGBColor(hex: ink2), id = RGBColor(hex: inkDim)
        if look.isClassic {
            return ResolvedPalette(
                ground: g, chrome: ch, panel: p, deck: p, raised: r, said: s,
                line: l, pixelShadow: ps,
                ink: i, ink2: i2, inkDim: id,
                signal: sig, busy: sig,
                waiting: RGBColor(hex: 0xF5B942), done: RGBColor(hex: 0x34C77B), failed: RGBColor(hex: 0xFF5A36),
                fill: sig, onFill: sig.bestOnFill, accentClamped: false
            )
        } else {
            return ResolvedPalette(
                ground: g, chrome: ch, panel: ch, deck: p, raised: r, said: s,
                line: l, pixelShadow: ps,
                ink: i, ink2: i2, inkDim: id,
                signal: sig, busy: RGBColor(hex: 0x2EE6FF),
                waiting: RGBColor(hex: 0xFFB000), done: RGBColor(hex: 0x5EE07E), failed: RGBColor(hex: 0xFF5A36),
                fill: i, onFill: g, accentClamped: false
            )
        }
    }

    // MARK: - Christmas Holiday Palettes (exact v1.5.40 values)

    public static func christmas(dark: Bool, look: InterfaceLook) -> ResolvedPalette {
        if look.isClassic {
            if dark {
                return ResolvedPalette(
                    ground: RGBColor(hex: 0x0B110E), chrome: RGBColor(hex: 0x131C17), panel: RGBColor(hex: 0x15201A),
                    deck: RGBColor(hex: 0x15201A), raised: RGBColor(hex: 0x1C2B23), said: RGBColor(hex: 0x1A2821),
                    line: RGBColor(hex: 0x25342C), pixelShadow: RGBColor(hex: 0x0D1510),
                    ink: RGBColor(hex: 0xEEF2EE), ink2: RGBColor(hex: 0xA0B2A6), inkDim: RGBColor(hex: 0x73877A),
                    signal: RGBColor(hex: 0xE5484D), busy: RGBColor(hex: 0xE5484D),
                    waiting: RGBColor(hex: 0xF5B942), done: RGBColor(hex: 0x34C77B), failed: RGBColor(hex: 0xFF5A36),
                    fill: RGBColor(hex: 0xE5484D), onFill: RGBColor(hex: 0xFFFFFF), accentClamped: false
                )
            } else {
                return ResolvedPalette(
                    ground: RGBColor(hex: 0xF5F8FC), chrome: RGBColor(hex: 0xEBF1F8), panel: RGBColor(hex: 0xFFFFFF),
                    deck: RGBColor(hex: 0xFFFFFF), raised: RGBColor(hex: 0xE2EAF3), said: RGBColor(hex: 0xE8EFF7),
                    line: RGBColor(hex: 0xCFDCE9), pixelShadow: RGBColor(hex: 0xBBC9DA),
                    ink: RGBColor(hex: 0x17202A), ink2: RGBColor(hex: 0x485869), inkDim: RGBColor(hex: 0x6B7D90),
                    signal: RGBColor(hex: 0xC82834), busy: RGBColor(hex: 0xC82834),
                    waiting: RGBColor(hex: 0xC47F00), done: RGBColor(hex: 0x1E874B), failed: RGBColor(hex: 0xD9381E),
                    fill: RGBColor(hex: 0xC82834), onFill: RGBColor(hex: 0xFFFFFF), accentClamped: false
                )
            }
        } else {
            if dark {
                return ResolvedPalette(
                    ground: RGBColor(hex: 0x050907), chrome: RGBColor(hex: 0x0E1612), panel: RGBColor(hex: 0x101A15),
                    deck: RGBColor(hex: 0x0E1612), raised: RGBColor(hex: 0x192720), said: RGBColor(hex: 0x131F19),
                    line: RGBColor(hex: 0x24352B), pixelShadow: RGBColor(hex: 0x0D1510),
                    ink: RGBColor(hex: 0xECEAE4), ink2: RGBColor(hex: 0xA0B2A6), inkDim: RGBColor(hex: 0x73877A),
                    signal: RGBColor(hex: 0xFF4757), busy: RGBColor(hex: 0x5EE07E),
                    waiting: RGBColor(hex: 0xFFB000), done: RGBColor(hex: 0x5EE07E), failed: RGBColor(hex: 0xFF5A36),
                    fill: RGBColor(hex: 0xECEAE4), onFill: RGBColor(hex: 0x050907), accentClamped: false
                )
            } else {
                return ResolvedPalette(
                    ground: RGBColor(hex: 0xF3F7FB), chrome: RGBColor(hex: 0xE8EFF7), panel: RGBColor(hex: 0xF9FBFD),
                    deck: RGBColor(hex: 0xE8EFF7), raised: RGBColor(hex: 0xDFE8F2), said: RGBColor(hex: 0xE7EEF6),
                    line: RGBColor(hex: 0xC7D4E3), pixelShadow: RGBColor(hex: 0xBBC9DA),
                    ink: RGBColor(hex: 0x151B22), ink2: RGBColor(hex: 0x485564), inkDim: RGBColor(hex: 0x697788),
                    signal: RGBColor(hex: 0xC81E38), busy: RGBColor(hex: 0x1E874B),
                    waiting: RGBColor(hex: 0xB87000), done: RGBColor(hex: 0x1E874B), failed: RGBColor(hex: 0xD9381E),
                    fill: RGBColor(hex: 0x151B22), onFill: RGBColor(hex: 0xF3F7FB), accentClamped: false
                )
            }
        }
    }

    // MARK: - New Year's Day Holiday Palettes (Dark: Midnight Champagne Gold; Light L1: Morning Frost & Midnight Blue)

    public static func newYear(dark: Bool, look: InterfaceLook) -> ResolvedPalette {
        if look.isClassic {
            if dark {
                return ResolvedPalette(
                    ground: RGBColor(hex: 0x0B0F1A), chrome: RGBColor(hex: 0x121829), panel: RGBColor(hex: 0x151D30),
                    deck: RGBColor(hex: 0x151D30), raised: RGBColor(hex: 0x1E2840), said: RGBColor(hex: 0x222A42),
                    line: RGBColor(hex: 0x283450), pixelShadow: RGBColor(hex: 0x080B14),
                    ink: RGBColor(hex: 0xF4EFE6), ink2: RGBColor(hex: 0xAEB5C7), inkDim: RGBColor(hex: 0x7A839B),
                    signal: RGBColor(hex: 0xE8B949), busy: RGBColor(hex: 0xE8B949),
                    waiting: RGBColor(hex: 0xF58B2E), done: RGBColor(hex: 0x38C985), failed: RGBColor(hex: 0xF25C54),
                    fill: RGBColor(hex: 0xE8B949), onFill: RGBColor(hex: 0x0B0F1A), accentClamped: false
                )
            } else {
                return ResolvedPalette(
                    ground: RGBColor(hex: 0xF7F9FC), chrome: RGBColor(hex: 0xEEF2F8), panel: RGBColor(hex: 0xFFFFFF),
                    deck: RGBColor(hex: 0xFFFFFF), raised: RGBColor(hex: 0xE4EAF4), said: RGBColor(hex: 0xF0F4FA),
                    line: RGBColor(hex: 0xD5DFEE), pixelShadow: RGBColor(hex: 0xC4D1E4),
                    ink: RGBColor(hex: 0x151B28), ink2: RGBColor(hex: 0x465066), inkDim: RGBColor(hex: 0x626E85),
                    signal: RGBColor(hex: 0x24468E), busy: RGBColor(hex: 0x24468E),
                    waiting: RGBColor(hex: 0xB85E0B), done: RGBColor(hex: 0x1B7F4B), failed: RGBColor(hex: 0xC9352E),
                    fill: RGBColor(hex: 0x24468E), onFill: RGBColor(hex: 0xFFFFFF), accentClamped: false
                )
            }
        } else {
            if dark {
                return ResolvedPalette(
                    ground: RGBColor(hex: 0x060810), chrome: RGBColor(hex: 0x0E1322), panel: RGBColor(hex: 0x111728),
                    deck: RGBColor(hex: 0x0E1322), raised: RGBColor(hex: 0x192138), said: RGBColor(hex: 0x1A223A),
                    line: RGBColor(hex: 0x26314C), pixelShadow: RGBColor(hex: 0x080B14),
                    ink: RGBColor(hex: 0xF2EDE4), ink2: RGBColor(hex: 0xA8B0C4), inkDim: RGBColor(hex: 0x76809A),
                    signal: RGBColor(hex: 0xF5C451), busy: RGBColor(hex: 0x5AD2FF),
                    waiting: RGBColor(hex: 0xFFB020), done: RGBColor(hex: 0x5EE088), failed: RGBColor(hex: 0xFF5A52),
                    fill: RGBColor(hex: 0xF2EDE4), onFill: RGBColor(hex: 0x060810), accentClamped: false
                )
            } else {
                return ResolvedPalette(
                    ground: RGBColor(hex: 0xF5F7FB), chrome: RGBColor(hex: 0xEBF0F7), panel: RGBColor(hex: 0xFCFDFE),
                    deck: RGBColor(hex: 0xEBF0F7), raised: RGBColor(hex: 0xE1E8F3), said: RGBColor(hex: 0xEDF2F9),
                    line: RGBColor(hex: 0xCCD7E8), pixelShadow: RGBColor(hex: 0xBCC9DC),
                    ink: RGBColor(hex: 0x141926), ink2: RGBColor(hex: 0x444E63), inkDim: RGBColor(hex: 0x606B82),
                    signal: RGBColor(hex: 0x1E3F8A), busy: RGBColor(hex: 0x147299),
                    waiting: RGBColor(hex: 0xB55808), done: RGBColor(hex: 0x1C7D47), failed: RGBColor(hex: 0xC72E28),
                    fill: RGBColor(hex: 0x141926), onFill: RGBColor(hex: 0xF5F7FB), accentClamped: false
                )
            }
        }
    }

    // MARK: - Custom Palette Derivation & WCAG AA Guard (spec §1.4)

    public static func derive(custom: CustomPalette, dark: Bool, look: InterfaceLook) -> ResolvedPalette {
        let fallback = dark ? CustomPalette.seed(dark: .midnightSlate) : CustomPalette.seed(light: .winterFrost)
        let ground = custom.groundRGB ?? fallback.groundRGB ?? RGBColor(hex: dark ? 0x0E1621 : 0xF5F8FC)
        let chrome = custom.chromeRGB ?? fallback.chromeRGB ?? RGBColor(hex: dark ? 0x17212B : 0xEBF1F8)
        let said = custom.saidRGB ?? fallback.saidRGB ?? RGBColor(hex: dark ? 0x22364C : 0xE8EFF7)
        let rawAccent = custom.accentRGB ?? fallback.accentRGB ?? RGBColor(hex: dark ? 0x4EA4F6 : 0x1D6CE0)

        let panel: RGBColor = if dark {
            chrome.relativeLuminance < 0.08 ? chrome.shiftedLightness(0.035) : chrome
        } else {
            RGBColor(hex: 0xFFFFFF).blended(toward: ground, fraction: look.isClassic ? 0.06 : 0.12)
        }
        let line = chrome.shiftedLightness(dark ? 0.12 : -0.10)
        let raised = chrome.shiftedLightness(dark ? 0.06 : -0.04)
        let deck = look.isClassic ? panel : chrome
        let pixelShadow: RGBColor = if dark {
            ground.relativeLuminance < 0.005 ? RGBColor(hex: 0x1C1C22) : ground.shiftedLightness(-0.20)
        } else {
            line.shiftedLightness(-0.12)
        }

        let surfaces = [panel, ground]
        let groundHSL = ground.toHSL()
        let tintSat = min(0.18, groundHSL.s * 0.45)

        // Choose dark vs light ink direction based on actual canvas luminance so even inverted surfaces remain readable.
        let avgLum = (panel.relativeLuminance + ground.relativeLuminance) * 0.5
        let preferDarkInk = avgLum >= 0.35

        let inkSeed = RGBColor.fromHSL(h: groundHSL.h, s: tintSat, l: preferDarkInk ? 0.13 : 0.94)
        let ink2Seed = RGBColor.fromHSL(h: groundHSL.h, s: tintSat, l: preferDarkInk ? 0.34 : 0.68)
        let inkDimSeed = RGBColor.fromHSL(h: groundHSL.h, s: tintSat * 0.85, l: preferDarkInk ? 0.48 : 0.52)

        let ink = enforceContrast(inkSeed, against: surfaces, minRatio: 7.0, preferDarker: preferDarkInk).color
        let ink2 = enforceContrast(ink2Seed, against: surfaces, minRatio: 4.5, preferDarker: preferDarkInk).color
        let inkDim = enforceContrast(inkDimSeed, against: surfaces, minRatio: 3.5, preferDarker: preferDarkInk).color

        let accentResult = enforceContrast(rawAccent, against: surfaces, minRatio: 4.5, preferDarker: preferDarkInk)
        let signal = accentResult.color

        if look.isClassic {
            return ResolvedPalette(
                ground: ground, chrome: chrome, panel: panel, deck: deck, raised: raised, said: said,
                line: line, pixelShadow: pixelShadow,
                ink: ink, ink2: ink2, inkDim: inkDim,
                signal: signal, busy: signal,
                waiting: RGBColor(hex: dark ? 0xF5B942 : 0xC47F00),
                done: RGBColor(hex: dark ? 0x34C77B : 0x1E874B),
                failed: RGBColor(hex: dark ? 0xFF5A36 : 0xD9381E),
                fill: signal, onFill: signal.bestOnFill,
                accentClamped: accentResult.adjusted
            )
        } else {
            return ResolvedPalette(
                ground: ground, chrome: chrome, panel: panel, deck: deck, raised: raised, said: said,
                line: line, pixelShadow: pixelShadow,
                ink: ink, ink2: ink2, inkDim: inkDim,
                signal: signal, busy: RGBColor(hex: dark ? 0x2EE6FF : 0x0086A8),
                waiting: RGBColor(hex: dark ? 0xFFB000 : 0xB87000),
                done: RGBColor(hex: dark ? 0x5EE07E : 0x1E874B),
                failed: RGBColor(hex: dark ? 0xFF5A36 : 0xD7261B),
                fill: ink, onFill: ground,
                accentClamped: accentResult.adjusted
            )
        }
    }

    /// Adjusts `color`'s HSL lightness as little as possible until its minimum WCAG contrast against `backgrounds`
    /// reaches `minRatio` (or maximizes contrast if the surfaces leave no hue solution).
    public static func enforceContrast(
        _ color: RGBColor,
        against backgrounds: [RGBColor],
        minRatio: Double,
        preferDarker: Bool
    ) -> (color: RGBColor, adjusted: Bool) {
        func minContrast(_ candidate: RGBColor) -> Double {
            backgrounds.map { RGBColor.contrastRatio(candidate, $0) }.min() ?? 21.0
        }

        if minContrast(color) >= minRatio {
            return (color, false)
        }

        let hsl = color.toHSL()

        func search(darker: Bool) -> RGBColor? {
            let extremeL: Double = darker ? 0.0 : 1.0
            let extreme = RGBColor.fromHSL(h: hsl.h, s: hsl.s, l: extremeL)
            guard minContrast(extreme) >= minRatio else { return nil }
            var lo = darker ? 0.0 : hsl.l
            var hi = darker ? hsl.l : 1.0
            var best = extreme
            for _ in 0..<24 {
                let mid = (lo + hi) * 0.5
                let probe = RGBColor.fromHSL(h: hsl.h, s: hsl.s, l: mid)
                if minContrast(probe) >= minRatio {
                    best = probe
                    if darker { lo = mid } else { hi = mid }
                } else {
                    if darker { hi = mid } else { lo = mid }
                }
            }
            return best
        }

        if let found = search(darker: preferDarker) {
            return (found, true)
        }
        if let found = search(darker: !preferDarker) {
            return (found, true)
        }

        // Neither pure lightness extreme reached `minRatio` (e.g. mid-gray canvas): choose maximum contrast black/white.
        let black = RGBColor(hex: 0x000000)
        let white = RGBColor(hex: 0xFFFFFF)
        let best = minContrast(black) >= minContrast(white) ? black : white
        return (best, true)
    }
}
