package com.agentswitch.kit.design

import com.agentswitch.kit.support.KitJson
import kotlinx.serialization.Serializable
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow
import kotlin.math.roundToInt

/** Curated Light mode color palettes + Custom (#5564). */
enum class LightPaletteId(val rawValue: String, val label: String, val subtitle: String) {
    Default("default", "Default", "Crisp system neutral"),
    WinterFrost("winterFrost", "Winter Frost", "Icy blue canvas, pure white cards"),
    WarmPaper("warmPaper", "Warm Paper", "Soft warm ivory for long reading"),
    MatchaMist("matchaMist", "Matcha Mist", "Calm sage tint with pine accents"),
    LavenderCloud("lavenderCloud", "Lavender Cloud", "Light lilac with iris violet accents"),
    RoseQuartz("roseQuartz", "Rose Quartz", "Snow blush with berry crimson accents"),
    Custom("custom", "Custom", "Your personalized light colors");

    companion object {
        const val key = "palette.light"
        val presets: List<LightPaletteId> = entries.filter { it != Custom }
        fun load(raw: String?): LightPaletteId = entries.firstOrNull { it.rawValue == raw } ?: Default
    }
}

/** Curated Dark mode color palettes + Custom (#5564). */
enum class DarkPaletteId(val rawValue: String, val label: String, val subtitle: String) {
    Default("default", "Default", "Clean charcoal & pure black"),
    PineNight("pineNight", "Pine Night", "Deep evergreen forest night"),
    MidnightSlate("midnightSlate", "Midnight Slate", "Deep ocean navy night"),
    NordicFrost("nordicFrost", "Nordic Frost", "Cool low-glare arctic slate"),
    WarmEspresso("warmEspresso", "Warm Espresso", "Cozy dark roast with warm amber"),
    OledBlack("oledBlack", "OLED Black", "True black with aurora violet"),
    Custom("custom", "Custom", "Your personalized dark colors");

    companion object {
        const val key = "palette.dark"
        val presets: List<DarkPaletteId> = entries.filter { it != Custom }
        fun load(raw: String?): DarkPaletteId = entries.firstOrNull { it.rawValue == raw } ?: Default
    }
}

/** User-edited 4-slot Telegram-style custom palette persisted as JSON under `palette.custom.{light,dark}`. */
@Serializable
data class CustomPalette(
    val base: String = "default",
    val accent: String,
    val ground: String,
    val chrome: String,
    val said: String,
) {
    fun encode(): String = KitJson.encodeToString(serializer(), this)

    companion object {
        const val lightKey = "palette.custom.light"
        const val darkKey = "palette.custom.dark"

        fun decode(raw: String?): CustomPalette? = raw?.takeIf { it.isNotBlank() }?.let {
            runCatching { KitJson.decodeFromString(serializer(), it) }.getOrNull()
        }

        /** Seeds a custom palette from any curated preset ID. */
        fun fromPreset(dark: Boolean, presetId: String, look: InterfaceLook = InterfaceLook.Classic): CustomPalette {
            val tokens = if (dark) {
                val id = DarkPaletteId.load(presetId).let { if (it == DarkPaletteId.Custom) DarkPaletteId.Default else it }
                PaletteCatalog.darkPreset(id, look)
            } else {
                val id = LightPaletteId.load(presetId).let { if (it == LightPaletteId.Custom) LightPaletteId.Default else it }
                PaletteCatalog.lightPreset(id, look)
            }
            val cleanBase = if (dark) {
                DarkPaletteId.load(presetId).let { if (it == DarkPaletteId.Custom) DarkPaletteId.Default.rawValue else it.rawValue }
            } else {
                LightPaletteId.load(presetId).let { if (it == LightPaletteId.Custom) LightPaletteId.Default.rawValue else it.rawValue }
            }
            return CustomPalette(
                base = cleanBase,
                accent = ColorMath.formatHex(tokens.signal),
                ground = ColorMath.formatHex(tokens.base),
                chrome = ColorMath.formatHex(tokens.chrome),
                said = ColorMath.formatHex(tokens.said),
            )
        }
    }
}

/** Pure 24-bit RGB token set mapping 1:1 to Android `Palette` (and Mac/iOS color tokens). */
data class PaletteTokens(
    val dark: Boolean,
    val signal: Int,
    val busy: Int,
    val waiting: Int,
    val done: Int,
    val failed: Int,
    val base: Int,
    val chrome: Int,
    val panel: Int,
    val raised: Int,
    val said: Int,
    val line: Int,
    val pixelShadow: Int,
    val deck: Int,
    val ink: Int,
    val secondaryInk: Int,
    val inkDim: Int,
    val top: Int,
    val topDeep: Int,
    val fill: Int,
    val onFill: Int,
    /** True when the WCAG AA guard adjusted the user's raw custom accent to preserve >= 4.5:1 readability. */
    val accentAdjusted: Boolean = false,
)

/** Pure WCAG 2.1 color math & HSL utilities used for custom palette derivation and live contrast badges. */
object ColorMath {
    fun parseHex(hex: String): Int? {
        val clean = hex.trim().removePrefix("#")
        if (clean.length != 6) return null
        return clean.toIntOrNull(16)
    }

    fun formatHex(rgb: Int): String = "#%06X".format(rgb and 0xFFFFFF)

    fun r(rgb: Int): Int = (rgb ushr 16) and 0xFF
    fun g(rgb: Int): Int = (rgb ushr 8) and 0xFF
    fun b(rgb: Int): Int = rgb and 0xFF

    fun rgb(r: Int, g: Int, b: Int): Int =
        ((r.coerceIn(0, 255) shl 16) or (g.coerceIn(0, 255) shl 8) or b.coerceIn(0, 255))

    fun relativeLuminance(rgb: Int): Double {
        fun lin(c: Int): Double {
            val s = c / 255.0
            return if (s <= 0.03928) s / 12.92 else ((s + 0.055) / 1.055).pow(2.4)
        }
        return 0.2126 * lin(r(rgb)) + 0.7152 * lin(g(rgb)) + 0.0722 * lin(b(rgb))
    }

    /** Exact WCAG 2.1 contrast ratio between 1.0 and 21.0. */
    fun contrastRatio(fg: Int, bg: Int): Double {
        val l1 = relativeLuminance(fg)
        val l2 = relativeLuminance(bg)
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }

    /** Highest-contrast foreground (`#FFFFFF` vs `#151B22`) on [bg]. */
    fun bestOnColor(bg: Int): Int =
        if (contrastRatio(0xFFFFFF, bg) >= contrastRatio(0x151B22, bg)) 0xFFFFFF else 0x151B22

    /** Linear RGB blend from [a] toward [b] by [t] in [0, 1]. */
    fun blend(a: Int, b: Int, t: Double): Int {
        val k = t.coerceIn(0.0, 1.0)
        return rgb(
            (r(a) + (r(b) - r(a)) * k).roundToInt(),
            (g(a) + (g(b) - g(a)) * k).roundToInt(),
            (b(a) + (b(b) - b(a)) * k).roundToInt(),
        )
    }

    /** Returns `(hue 0..360, sat 0..1, light 0..1)`. */
    fun rgbToHsl(rgb: Int): Triple<Double, Double, Double> {
        val rf = r(rgb) / 255.0
        val gf = g(rgb) / 255.0
        val bf = b(rgb) / 255.0
        val maxC = max(rf, max(gf, bf))
        val minC = min(rf, min(gf, bf))
        val d = maxC - minC
        val l = (maxC + minC) / 2.0
        val s = if (d == 0.0) 0.0 else d / (1.0 - abs(2.0 * l - 1.0))
        val h = when {
            d == 0.0 -> 0.0
            maxC == rf -> 60.0 * (((gf - bf) / d) % 6.0)
            maxC == gf -> 60.0 * (((bf - rf) / d) + 2.0)
            else -> 60.0 * (((rf - gf) / d) + 4.0)
        }
        return Triple((h + 360.0) % 360.0, s.coerceIn(0.0, 1.0), l.coerceIn(0.0, 1.0))
    }

    fun hslToRgb(h: Double, s: Double, l: Double): Int {
        val hue = ((h % 360.0) + 360.0) % 360.0
        val sat = s.coerceIn(0.0, 1.0)
        val light = l.coerceIn(0.0, 1.0)
        val c = (1.0 - abs(2.0 * light - 1.0)) * sat
        val x = c * (1.0 - abs(((hue / 60.0) % 2.0) - 1.0))
        val m = light - c / 2.0
        val (r1, g1, b1) = when {
            hue < 60.0 -> Triple(c, x, 0.0)
            hue < 120.0 -> Triple(x, c, 0.0)
            hue < 180.0 -> Triple(0.0, c, x)
            hue < 240.0 -> Triple(0.0, x, c)
            hue < 300.0 -> Triple(x, 0.0, c)
            else -> Triple(c, 0.0, x)
        }
        return rgb(
            ((r1 + m) * 255.0).roundToInt(),
            ((g1 + m) * 255.0).roundToInt(),
            ((b1 + m) * 255.0).roundToInt(),
        )
    }

    fun shiftLightness(rgb: Int, delta: Double): Int {
        val (h, s, l) = rgbToHsl(rgb)
        return hslToRgb(h, s, (l + delta).coerceIn(0.0, 1.0))
    }

    /**
     * Adjusts [fg]'s HSL lightness (darkening in Light mode, lightening in Dark mode) until contrast against BOTH
     * [bgA] and [bgB] meets [minRatio]. Returns `(clampedColor, wasAdjusted)`.
     */
    fun clampContrast(fg: Int, bgA: Int, bgB: Int, minRatio: Double, darken: Boolean): Pair<Int, Boolean> {
        fun meets(c: Int) = contrastRatio(c, bgA) >= minRatio && contrastRatio(c, bgB) >= minRatio
        if (meets(fg)) return fg to false
        val (h, s, l0) = rgbToHsl(fg)
        val step = if (darken) -0.02 else 0.02
        var l = l0
        repeat(52) {
            l = (l + step).coerceIn(0.02, 0.98)
            val candidate = hslToRgb(h, s, l)
            if (meets(candidate)) return candidate to true
        }
        // Fallback: gently desaturate toward black/white if an extreme hue can't pass at full saturation.
        val target = if (darken) 0x0E1217 else 0xF8FAFC
        for (i in 1..40) {
            val candidate = blend(hslToRgb(h, s, l), target, i / 40.0)
            if (meets(candidate)) return candidate to true
        }
        return target to true
    }
}

/**
 * Exact curated palettes & custom derivation rules (`palette-5564-impl-spec.md` §1.3–§1.5).
 * Raw terminal canvas & ANSI colors are never driven by this catalog.
 */
object PaletteCatalog {
    // Existing default palettes (100% unchanged when preset == Default and no holiday overrides).
    val classicLightDefault = PaletteTokens(
        dark = false, signal = 0x007AFF, busy = 0x007AFF, waiting = 0xFF9500, done = 0x34C759, failed = 0xFF3B30,
        base = 0xF2F2F7, chrome = 0xF1F2F6, panel = 0xFFFFFF, raised = 0xE9E9EB, said = 0xEBF3FF,
        line = 0xDCDCE0, pixelShadow = 0xCFC9BC, deck = 0xFFFFFF,
        ink = 0x1D1D1F, secondaryInk = 0x4A4A4F, inkDim = 0x6E6E73,
        top = 0x8E5CF7, topDeep = 0x2F3DC8, fill = 0x007AFF, onFill = 0xFFFFFF,
    )
    val classicDarkDefault = PaletteTokens(
        dark = true, signal = 0x0A84FF, busy = 0x0A84FF, waiting = 0xFF9F0A, done = 0x30D158, failed = 0xFF453A,
        base = 0x000000, chrome = 0x191A1E, panel = 0x1C1C1E, raised = 0x2C2C2E, said = 0x172435,
        line = 0x38383A, pixelShadow = 0x2C2A28, deck = 0x1C1C1E,
        ink = 0xF2F2F7, secondaryInk = 0xA2A2A8, inkDim = 0x6C6C72,
        top = 0xA58BFF, topDeep = 0x3D4BE0, fill = 0x0A84FF, onFill = 0xFFFFFF,
    )
    val pixelLightDefault = PaletteTokens(
        dark = false, signal = 0xE0106E, busy = 0x0086A8, waiting = 0xC27400, done = 0x3F8F00, failed = 0xD7261B,
        base = 0xFAF9F6, chrome = 0xF3F1EC, panel = 0xF3F1EC, raised = 0xEAE7E0, said = 0xEAE7E0,
        line = 0xDCD8CF, pixelShadow = 0xCFC9BC, deck = 0xF2F0EB,
        ink = 0x151413, secondaryInk = 0x524E48, inkDim = 0x6E6960,
        top = 0x7A3CF0, topDeep = 0x3B3FD8, fill = 0x151413, onFill = 0xFAF9F6,
    )
    val pixelDarkDefault = PaletteTokens(
        dark = true, signal = 0xFF2E88, busy = 0x2EE6FF, waiting = 0xFFB000, done = 0x9BE22D, failed = 0xFF4A3D,
        base = 0x000000, chrome = 0x121212, panel = 0x121212, raised = 0x1F1F1F, said = 0x1F1F1F,
        line = 0x262524, pixelShadow = 0x2C2A28, deck = 0x141414,
        ink = 0xECEAE4, secondaryInk = 0xACA9A2, inkDim = 0x7E7B75,
        top = 0xA98BFF, topDeep = 0x4B4FE0, fill = 0xECEAE4, onFill = 0x000000,
    )

    // Christmas holiday palettes (active when HolidayTheme.Christmas && !decorationsOnly).
    val classicLightChristmas = PaletteTokens(
        dark = false, signal = 0xC82834, busy = 0xC82834, waiting = 0xC47F00, done = 0x1E874B, failed = 0xD9381E,
        base = 0xF5F8FC, chrome = 0xEBF1F8, panel = 0xFFFFFF, raised = 0xE2EAF3, said = 0xFBECEF,
        line = 0xCFDCE9, pixelShadow = 0xBBC9DA, deck = 0xFFFFFF,
        ink = 0x17202A, secondaryInk = 0x485869, inkDim = 0x6B7D90,
        top = 0x8E5CF7, topDeep = 0x2F3DC8, fill = 0xC82834, onFill = 0xFFFFFF,
    )
    val classicDarkChristmas = PaletteTokens(
        dark = true, signal = 0xE5484D, busy = 0xE5484D, waiting = 0xF5B942, done = 0x34C77B, failed = 0xFF5A36,
        base = 0x0B110E, chrome = 0x131C17, panel = 0x15201A, raised = 0x1C2B23, said = 0x27191B,
        line = 0x25342C, pixelShadow = 0x0D1510, deck = 0x15201A,
        ink = 0xEEF2EE, secondaryInk = 0xA0B2A6, inkDim = 0x73877A,
        top = 0xA58BFF, topDeep = 0x3D4BE0, fill = 0xE5484D, onFill = 0xFFFFFF,
    )
    val pixelLightChristmas = PaletteTokens(
        dark = false, signal = 0xC81E38, busy = 0x1E874B, waiting = 0xB87000, done = 0x1E874B, failed = 0xD9381E,
        base = 0xF3F7FB, chrome = 0xE8EFF7, panel = 0xF9FBFD, raised = 0xDFE8F2, said = 0xDFE8F2,
        line = 0xC7D4E3, pixelShadow = 0xBBC9DA, deck = 0xE8EFF7,
        ink = 0x151B22, secondaryInk = 0x485564, inkDim = 0x697788,
        top = 0x7A3CF0, topDeep = 0x3B3FD8, fill = 0x151B22, onFill = 0xF3F7FB,
    )
    val pixelDarkChristmas = PaletteTokens(
        dark = true, signal = 0xFF4757, busy = 0x5EE07E, waiting = 0xFFB000, done = 0x5EE07E, failed = 0xFF5A36,
        base = 0x050907, chrome = 0x0E1612, panel = 0x101A15, raised = 0x192720, said = 0x192720,
        line = 0x24352B, pixelShadow = 0x0D1510, deck = 0x0E1612,
        ink = 0xECEAE4, secondaryInk = 0xA0B2A6, inkDim = 0x73877A,
        top = 0xA98BFF, topDeep = 0x4B4FE0, fill = 0xECEAE4, onFill = 0x050907,
    )

    // New Year's Day holiday palettes (Dark: Midnight Champagne Gold; Light L1: Crisp Morning Mist White + Midnight Blue & Gold).
    val classicLightNewYear = PaletteTokens(
        dark = false, signal = 0x24468E, busy = 0x24468E, waiting = 0xB85E0B, done = 0x1B7F4B, failed = 0xC9352E,
        base = 0xF7F9FC, chrome = 0xEEF2F8, panel = 0xFFFFFF, raised = 0xE4EAF4, said = 0xF0F4FA,
        line = 0xD5DFEE, pixelShadow = 0xC4D1E4, deck = 0xFFFFFF,
        ink = 0x151B28, secondaryInk = 0x465066, inkDim = 0x626E85,
        top = 0x8E5CF7, topDeep = 0x2F3DC8, fill = 0x24468E, onFill = 0xFFFFFF,
    )
    val classicDarkNewYear = PaletteTokens(
        dark = true, signal = 0xE8B949, busy = 0xE8B949, waiting = 0xF58B2E, done = 0x38C985, failed = 0xF25C54,
        base = 0x0B0F1A, chrome = 0x121829, panel = 0x151D30, raised = 0x1E2840, said = 0x222A42,
        line = 0x283450, pixelShadow = 0x080B14, deck = 0x151D30,
        ink = 0xF4EFE6, secondaryInk = 0xAEB5C7, inkDim = 0x7A839B,
        top = 0xA58BFF, topDeep = 0x3D4BE0, fill = 0xE8B949, onFill = 0x0B0F1A,
    )
    val pixelLightNewYear = PaletteTokens(
        dark = false, signal = 0x1E3F8A, busy = 0x147299, waiting = 0xB55808, done = 0x1C7D47, failed = 0xC72E28,
        base = 0xF5F7FB, chrome = 0xEBF0F7, panel = 0xFCFDFE, raised = 0xE1E8F3, said = 0xEDF2F9,
        line = 0xCCD7E8, pixelShadow = 0xBCC9DC, deck = 0xEBF0F7,
        ink = 0x141926, secondaryInk = 0x444E63, inkDim = 0x606B82,
        top = 0x7A3CF0, topDeep = 0x3B3FD8, fill = 0x141926, onFill = 0xF5F7FB,
    )
    val pixelDarkNewYear = PaletteTokens(
        dark = true, signal = 0xF5C451, busy = 0x5AD2FF, waiting = 0xFFB020, done = 0x5EE088, failed = 0xFF5A52,
        base = 0x060810, chrome = 0x0E1322, panel = 0x111728, raised = 0x192138, said = 0x1A223A,
        line = 0x26314C, pixelShadow = 0x080B14, deck = 0x0E1322,
        ink = 0xF2EDE4, secondaryInk = 0xA8B0C4, inkDim = 0x76809A,
        top = 0xA98BFF, topDeep = 0x4B4FE0, fill = 0xF2EDE4, onFill = 0x060810,
    )

    private fun makeLight(
        look: InterfaceLook,
        ground: Int, chrome: Int, panel: Int, said: Int, line: Int,
        ink: Int, ink2: Int, inkDim: Int, accent: Int,
        done: Int = 0x1E874B, waiting: Int = 0xC47F00, failed: Int = 0xD9381E,
    ): PaletteTokens {
        val raised = ColorMath.shiftLightness(chrome, -0.04)
        val pixelShadow = ColorMath.shiftLightness(line, -0.10)
        return if (look.isClassic) {
            PaletteTokens(
                dark = false, signal = accent, busy = accent, waiting = waiting, done = done, failed = failed,
                base = ground, chrome = chrome, panel = panel, raised = raised, said = said,
                line = line, pixelShadow = pixelShadow, deck = panel,
                ink = ink, secondaryInk = ink2, inkDim = inkDim,
                top = 0x8E5CF7, topDeep = 0x2F3DC8, fill = accent, onFill = ColorMath.bestOnColor(accent),
            )
        } else {
            val pxPanel = ColorMath.blend(panel, ground, 0.25)
            val pxDeck = chrome
            PaletteTokens(
                dark = false, signal = accent, busy = accent, waiting = waiting, done = done, failed = failed,
                base = ground, chrome = chrome, panel = pxPanel, raised = raised, said = said,
                line = line, pixelShadow = pixelShadow, deck = pxDeck,
                ink = ink, secondaryInk = ink2, inkDim = inkDim,
                top = 0x7A3CF0, topDeep = 0x3B3FD8, fill = ink, onFill = ground,
            )
        }
    }

    private fun makeDark(
        look: InterfaceLook,
        ground: Int, chrome: Int, panel: Int, said: Int, line: Int,
        ink: Int, ink2: Int, inkDim: Int, accent: Int, pixelShadow: Int,
        done: Int = 0x34C77B, waiting: Int = 0xF5B942, failed: Int = 0xFF5A36,
    ): PaletteTokens {
        val raised = ColorMath.shiftLightness(panel, +0.05)
        return if (look.isClassic) {
            PaletteTokens(
                dark = true, signal = accent, busy = accent, waiting = waiting, done = done, failed = failed,
                base = ground, chrome = chrome, panel = panel, raised = raised, said = said,
                line = line, pixelShadow = pixelShadow, deck = panel,
                ink = ink, secondaryInk = ink2, inkDim = inkDim,
                top = 0xA58BFF, topDeep = 0x3D4BE0, fill = accent, onFill = ColorMath.bestOnColor(accent),
            )
        } else {
            val pxDeck = ColorMath.blend(ground, panel, 0.78)
            PaletteTokens(
                dark = true, signal = accent, busy = accent, waiting = waiting, done = done, failed = failed,
                base = ground, chrome = chrome, panel = panel, raised = raised, said = said,
                line = line, pixelShadow = pixelShadow, deck = pxDeck,
                ink = ink, secondaryInk = ink2, inkDim = inkDim,
                top = 0xA98BFF, topDeep = 0x4B4FE0, fill = ink, onFill = ground,
            )
        }
    }

    fun lightPreset(id: LightPaletteId, look: InterfaceLook = InterfaceLook.Classic): PaletteTokens = when (id) {
        LightPaletteId.Default, LightPaletteId.Custom -> if (look.isClassic) classicLightDefault else pixelLightDefault
        LightPaletteId.WinterFrost -> makeLight(
            look, ground = 0xF5F8FC, chrome = 0xEBF1F8, panel = 0xFFFFFF, said = 0xE8EFF7, line = 0xCFDCE9,
            ink = 0x17202A, ink2 = 0x485869, inkDim = 0x6B7D90, accent = 0x1D6CE0,
        )
        LightPaletteId.WarmPaper -> makeLight(
            look, ground = 0xFBF8F3, chrome = 0xF3EDE2, panel = 0xFFFDF9, said = 0xEFE7DA, line = 0xE4DACB,
            ink = 0x241E18, ink2 = 0x5C5145, inkDim = 0x7C7062, accent = 0xC2562A,
        )
        LightPaletteId.MatchaMist -> makeLight(
            look, ground = 0xF4F8F4, chrome = 0xE8F0E8, panel = 0xFFFFFF, said = 0xE5EFE7, line = 0xCEDDD0,
            ink = 0x17241B, ink2 = 0x4A5E50, inkDim = 0x6A7E70, accent = 0x1E824C,
        )
        LightPaletteId.LavenderCloud -> makeLight(
            look, ground = 0xF7F5FC, chrome = 0xEEEAF8, panel = 0xFFFFFF, said = 0xEBE5F7, line = 0xDBD4EE,
            ink = 0x1E1A2B, ink2 = 0x554E6B, inkDim = 0x736C8A, accent = 0x6D4AFF,
        )
        LightPaletteId.RoseQuartz -> makeLight(
            look, ground = 0xFBF6F7, chrome = 0xF4E9EC, panel = 0xFFFFFF, said = 0xF4E7EA, line = 0xE8D3D8,
            ink = 0x26181C, ink2 = 0x644A52, inkDim = 0x826770, accent = 0xC82848,
        )
    }

    fun darkPreset(id: DarkPaletteId, look: InterfaceLook = InterfaceLook.Classic): PaletteTokens = when (id) {
        DarkPaletteId.Default, DarkPaletteId.Custom -> if (look.isClassic) classicDarkDefault else pixelDarkDefault
        DarkPaletteId.PineNight -> makeDark(
            look, ground = 0x0B110E, chrome = 0x131C17, panel = 0x15201A, said = 0x1A2821, line = 0x25342C,
            ink = 0xEEF2EE, ink2 = 0xA0B2A6, inkDim = 0x73877A, accent = 0x34C77B, pixelShadow = 0x0D1510,
        )
        DarkPaletteId.MidnightSlate -> makeDark(
            look, ground = 0x0E1621, chrome = 0x17212B, panel = 0x17212B, said = 0x22364C, line = 0x243447,
            ink = 0xEDF3FA, ink2 = 0x8EA4BC, inkDim = 0x6A819A, accent = 0x4EA4F6, pixelShadow = 0x0A1018,
        )
        DarkPaletteId.NordicFrost -> makeDark(
            look, ground = 0x161B24, chrome = 0x1E2532, panel = 0x222B3A, said = 0x293447, line = 0x2E3A4E,
            ink = 0xECEFF4, ink2 = 0x9AA9BF, inkDim = 0x76879E, accent = 0x76C4E8, pixelShadow = 0x10141C,
        )
        DarkPaletteId.WarmEspresso -> makeDark(
            look, ground = 0x14110F, chrome = 0x1E1916, panel = 0x221C19, said = 0x2C2420, line = 0x352C27,
            ink = 0xF2ECE6, ink2 = 0xAE9F93, inkDim = 0x887A6F, accent = 0xE8964A, pixelShadow = 0x0E0B0A,
        )
        DarkPaletteId.OledBlack -> makeDark(
            look, ground = 0x000000, chrome = 0x0C0C0E, panel = 0x111114, said = 0x1A1A22, line = 0x23232A,
            ink = 0xF2F2F7, ink2 = 0x9E9EA8, inkDim = 0x767680, accent = 0x8E70FF, pixelShadow = 0x1C1C22,
        )
    }

    /**
     * Derives the complete token set from the 4 Telegram-style custom slots with built-in WCAG AA contrast clamping:
     * - `ink` >= 7.0:1, `secondaryInk` >= 4.5:1, `inkDim` >= 3.5:1 against both `panel` and `ground`
     * - `signal` >= 4.5:1 against both `panel` and `ground` (`accentAdjusted = true` when clamped)
     * - `onFill` automatically picks `#FFFFFF` vs `#151B22` for maximum contrast on `fill`
     */
    fun deriveCustom(look: InterfaceLook, dark: Boolean, custom: CustomPalette): PaletteTokens {
        val fallback = if (dark) {
            darkPreset(DarkPaletteId.load(custom.base), look)
        } else {
            lightPreset(LightPaletteId.load(custom.base), look)
        }
        val ground = ColorMath.parseHex(custom.ground) ?: fallback.base
        val chrome = ColorMath.parseHex(custom.chrome) ?: fallback.chrome
        val said = ColorMath.parseHex(custom.said) ?: fallback.said
        val rawAccent = ColorMath.parseHex(custom.accent) ?: fallback.signal

        val panel = if (!dark) {
            if (look.isClassic) ColorMath.blend(0xFFFFFF, ground, 0.04) else ColorMath.blend(0xFFFFFF, ground, 0.12)
        } else {
            val lGround = ColorMath.relativeLuminance(ground)
            val lChrome = ColorMath.relativeLuminance(chrome)
            if (lChrome <= lGround + 0.01) ColorMath.shiftLightness(chrome, +0.035) else chrome
        }
        val line = if (!dark) ColorMath.shiftLightness(chrome, -0.10) else ColorMath.shiftLightness(chrome, +0.12)
        val raised = if (!dark) ColorMath.shiftLightness(chrome, -0.04) else ColorMath.shiftLightness(chrome, +0.06)
        val deck = if (look.isClassic) panel else if (!dark) ColorMath.blend(ground, chrome, 0.65) else ColorMath.blend(ground, panel, 0.78)
        val pixelShadow = if (!dark) {
            ColorMath.shiftLightness(line, -0.12)
        } else {
            val darkened = ColorMath.shiftLightness(ground, -0.20)
            if (darkened == ground) ColorMath.blend(ground, line, 0.45) else darkened
        }

        // Harmonize neutral text hues gently with canvas ground, then strictly clamp to WCAG AA/AAA floors.
        val (hue, sat, _) = ColorMath.rgbToHsl(ground)
        val inkSat = (sat * 0.25).coerceAtMost(0.18)
        val rawInk = if (!dark) ColorMath.hslToRgb(hue, inkSat, 0.12) else ColorMath.hslToRgb(hue, inkSat, 0.94)
        val rawInk2 = if (!dark) ColorMath.hslToRgb(hue, inkSat, 0.34) else ColorMath.hslToRgb(hue, inkSat, 0.68)
        val rawInkDim = if (!dark) ColorMath.hslToRgb(hue, inkSat, 0.46) else ColorMath.hslToRgb(hue, inkSat, 0.52)

        val (ink, _) = ColorMath.clampContrast(rawInk, panel, ground, minRatio = 7.0, darken = !dark)
        val (ink2, _) = ColorMath.clampContrast(rawInk2, panel, ground, minRatio = 4.5, darken = !dark)
        val (inkDim, _) = ColorMath.clampContrast(rawInkDim, panel, ground, minRatio = 3.5, darken = !dark)
        val (signal, adjusted) = ColorMath.clampContrast(rawAccent, panel, ground, minRatio = 4.5, darken = !dark)

        val fill = if (look.isClassic) signal else ink
        val onFill = if (look.isClassic) ColorMath.bestOnColor(signal) else ColorMath.bestOnColor(ink)

        return PaletteTokens(
            dark = dark,
            signal = signal,
            busy = signal,
            waiting = fallback.waiting,
            done = fallback.done,
            failed = fallback.failed,
            base = ground,
            chrome = chrome,
            panel = panel,
            raised = raised,
            said = said,
            line = line,
            pixelShadow = pixelShadow,
            deck = deck,
            ink = ink,
            secondaryInk = ink2,
            inkDim = inkDim,
            top = fallback.top,
            topDeep = fallback.topDeep,
            fill = fill,
            onFill = onFill,
            accentAdjusted = adjusted,
        )
    }

    /**
     * Resolves the effective palette per spec §1.5:
     * 1. If `activeHoliday == Christmas && !decorationsOnly`: Christmas holiday palette.
     * 2. Otherwise: independent Light or Dark palette (preset or custom).
     */
    fun resolve(
        look: InterfaceLook,
        dark: Boolean,
        lightId: LightPaletteId = LightPaletteId.Default,
        darkId: DarkPaletteId = DarkPaletteId.Default,
        customLight: CustomPalette? = null,
        customDark: CustomPalette? = null,
        activeHoliday: HolidayTheme = HolidayTheme.None,
        decorationsOnly: Boolean = false,
    ): PaletteTokens {
        if (activeHoliday != HolidayTheme.None && !decorationsOnly) {
            return when (activeHoliday) {
                HolidayTheme.Christmas -> if (look.isClassic) {
                    if (dark) classicDarkChristmas else classicLightChristmas
                } else {
                    if (dark) pixelDarkChristmas else pixelLightChristmas
                }
                HolidayTheme.NewYear -> if (look.isClassic) {
                    if (dark) classicDarkNewYear else classicLightNewYear
                } else {
                    if (dark) pixelDarkNewYear else pixelLightNewYear
                }
                HolidayTheme.None -> classicLightDefault
            }
        }
        return if (!dark) {
            if (lightId == LightPaletteId.Custom && customLight != null) deriveCustom(look, false, customLight)
            else lightPreset(lightId, look)
        } else {
            if (darkId == DarkPaletteId.Custom && customDark != null) deriveCustom(look, true, customDark)
            else darkPreset(darkId, look)
        }
    }
}
