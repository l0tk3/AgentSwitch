package com.agentswitch.kit

import com.agentswitch.kit.design.ColorMath
import com.agentswitch.kit.design.CustomPalette
import com.agentswitch.kit.design.DarkPaletteId
import com.agentswitch.kit.design.HolidayTheme
import com.agentswitch.kit.design.InterfaceLook
import com.agentswitch.kit.design.LightPaletteId
import com.agentswitch.kit.design.PaletteCatalog
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

class ColorPaletteTests {
    @Test
    fun curatedLightPresetsMatchExactSpecHexValues() {
        val wf = PaletteCatalog.lightPreset(LightPaletteId.WinterFrost, InterfaceLook.Classic)
        assertEquals(0xF5F8FC, wf.base)
        assertEquals(0xEBF1F8, wf.chrome)
        assertEquals(0xFFFFFF, wf.panel)
        assertEquals(0xE8EFF7, wf.said)
        assertEquals(0xCFDCE9, wf.line)
        assertEquals(0x17202A, wf.ink)
        assertEquals(0x485869, wf.secondaryInk)
        assertEquals(0x6B7D90, wf.inkDim)
        assertEquals(0x1D6CE0, wf.signal)

        val wp = PaletteCatalog.lightPreset(LightPaletteId.WarmPaper, InterfaceLook.Classic)
        assertEquals(0xFBF8F3, wp.base)
        assertEquals(0xF3EDE2, wp.chrome)
        assertEquals(0xFFFDF9, wp.panel)
        assertEquals(0xEFE7DA, wp.said)
        assertEquals(0xC2562A, wp.signal)

        val mm = PaletteCatalog.lightPreset(LightPaletteId.MatchaMist, InterfaceLook.Classic)
        assertEquals(0xF4F8F4, mm.base)
        assertEquals(0x1E824C, mm.signal)

        val lc = PaletteCatalog.lightPreset(LightPaletteId.LavenderCloud, InterfaceLook.Classic)
        assertEquals(0xF7F5FC, lc.base)
        assertEquals(0x6D4AFF, lc.signal)

        val rq = PaletteCatalog.lightPreset(LightPaletteId.RoseQuartz, InterfaceLook.Classic)
        assertEquals(0xFBF6F7, rq.base)
        assertEquals(0xC82848, rq.signal)

        // All curated Light presets meet WCAG AA contrast floors for text and accent.
        for (preset in LightPaletteId.presets) {
            for (look in InterfaceLook.entries) {
                val t = PaletteCatalog.lightPreset(preset, look)
                assertTrue(ColorMath.contrastRatio(t.ink, t.panel) >= 7.0, "${preset.rawValue}/${look.rawValue} ink contrast")
                assertTrue(ColorMath.contrastRatio(t.secondaryInk, t.panel) >= 4.5, "${preset.rawValue}/${look.rawValue} ink2 contrast")
                assertTrue(ColorMath.contrastRatio(t.signal, t.panel) >= 4.0, "${preset.rawValue}/${look.rawValue} accent contrast")
            }
        }
    }

    @Test
    fun curatedDarkPresetsMatchExactSpecHexValues() {
        val pn = PaletteCatalog.darkPreset(DarkPaletteId.PineNight, InterfaceLook.Classic)
        assertEquals(0x0B110E, pn.base)
        assertEquals(0x131C17, pn.chrome)
        assertEquals(0x15201A, pn.panel)
        assertEquals(0x1A2821, pn.said)
        assertEquals(0x25342C, pn.line)
        assertEquals(0x34C77B, pn.signal)
        assertEquals(0x0D1510, pn.pixelShadow)

        val ms = PaletteCatalog.darkPreset(DarkPaletteId.MidnightSlate, InterfaceLook.Classic)
        assertEquals(0x0E1621, ms.base)
        assertEquals(0x17212B, ms.chrome)
        assertEquals(0x17212B, ms.panel)
        assertEquals(0x22364C, ms.said)
        assertEquals(0x243447, ms.line)
        assertEquals(0x4EA4F6, ms.signal)
        assertEquals(0x0A1018, ms.pixelShadow)

        val nf = PaletteCatalog.darkPreset(DarkPaletteId.NordicFrost, InterfaceLook.Classic)
        assertEquals(0x161B24, nf.base)
        assertEquals(0x76C4E8, nf.signal)

        val we = PaletteCatalog.darkPreset(DarkPaletteId.WarmEspresso, InterfaceLook.Classic)
        assertEquals(0x14110F, we.base)
        assertEquals(0xE8964A, we.signal)

        val ob = PaletteCatalog.darkPreset(DarkPaletteId.OledBlack, InterfaceLook.Classic)
        assertEquals(0x000000, ob.base)
        assertEquals(0x0C0C0E, ob.chrome)
        assertEquals(0x111114, ob.panel)
        assertEquals(0x8E70FF, ob.signal)

        for (preset in DarkPaletteId.presets) {
            for (look in InterfaceLook.entries) {
                val t = PaletteCatalog.darkPreset(preset, look)
                assertTrue(ColorMath.contrastRatio(t.ink, t.panel) >= 7.0, "${preset.rawValue}/${look.rawValue} ink contrast")
                assertTrue(ColorMath.contrastRatio(t.secondaryInk, t.panel) >= 4.5, "${preset.rawValue}/${look.rawValue} ink2 contrast")
                assertTrue(ColorMath.contrastRatio(t.signal, t.panel) >= 4.0, "${preset.rawValue}/${look.rawValue} accent contrast")
            }
        }
    }

    @Test
    fun resolveAppliesIndependentLightAndDarkPalettesAndHolidayPrecedence() {
        val light = PaletteCatalog.resolve(
            look = InterfaceLook.Classic,
            dark = false,
            lightId = LightPaletteId.WarmPaper,
            darkId = DarkPaletteId.MidnightSlate,
            activeHoliday = HolidayTheme.None,
            decorationsOnly = false,
        )
        assertEquals(0xFBF8F3, light.base)
        assertEquals(0xC2562A, light.signal)

        val dark = PaletteCatalog.resolve(
            look = InterfaceLook.Classic,
            dark = true,
            lightId = LightPaletteId.WarmPaper,
            darkId = DarkPaletteId.MidnightSlate,
            activeHoliday = HolidayTheme.None,
            decorationsOnly = false,
        )
        assertEquals(0x0E1621, dark.base)
        assertEquals(0x4EA4F6, dark.signal)

        // Holiday active with decorationsOnly = false -> uses Christmas holiday palette.
        val holidayFull = PaletteCatalog.resolve(
            look = InterfaceLook.Classic,
            dark = true,
            lightId = LightPaletteId.WarmPaper,
            darkId = DarkPaletteId.MidnightSlate,
            activeHoliday = HolidayTheme.Christmas,
            decorationsOnly = false,
        )
        assertEquals(PaletteCatalog.classicDarkChristmas, holidayFull)

        // Holiday active with decorationsOnly = true -> preserves user's MidnightSlate palette!
        val holidayDecorOnly = PaletteCatalog.resolve(
            look = InterfaceLook.Classic,
            dark = true,
            lightId = LightPaletteId.WarmPaper,
            darkId = DarkPaletteId.MidnightSlate,
            activeHoliday = HolidayTheme.Christmas,
            decorationsOnly = true,
        )
        assertEquals(0x0E1621, holidayDecorOnly.base)
        assertEquals(0x4EA4F6, holidayDecorOnly.signal)

        // New Year holiday palettes (all 4 modes) + Decorations Only preservation + WCAG AA/AAA checks.
        val nyClassicDark = PaletteCatalog.resolve(InterfaceLook.Classic, dark = true, activeHoliday = HolidayTheme.NewYear)
        assertEquals(0x0B0F1A, nyClassicDark.base)
        assertEquals(0xE8B949, nyClassicDark.signal)
        assertEquals(0x0B0F1A, nyClassicDark.onFill)
        val nyClassicLight = PaletteCatalog.resolve(InterfaceLook.Classic, dark = false, activeHoliday = HolidayTheme.NewYear)
        assertEquals(0xF7F9FC, nyClassicLight.base)
        assertEquals(0xEEF2F8, nyClassicLight.chrome)
        assertEquals(0xFFFFFF, nyClassicLight.panel)
        assertEquals(0x24468E, nyClassicLight.signal)
        assertEquals(0xFFFFFF, nyClassicLight.onFill)
        val nyPixelDark = PaletteCatalog.resolve(InterfaceLook.Pixel, dark = true, activeHoliday = HolidayTheme.NewYear)
        assertEquals(0x060810, nyPixelDark.base)
        assertEquals(0xF5C451, nyPixelDark.signal)
        assertEquals(0x5AD2FF, nyPixelDark.busy)
        assertEquals(0x060810, nyPixelDark.onFill)
        val nyPixelLight = PaletteCatalog.resolve(InterfaceLook.Pixel, dark = false, activeHoliday = HolidayTheme.NewYear)
        assertEquals(0xF5F7FB, nyPixelLight.base)
        assertEquals(0xEBF0F7, nyPixelLight.chrome)
        assertEquals(0xFCFDFE, nyPixelLight.panel)
        assertEquals(0x1E3F8A, nyPixelLight.signal)
        assertEquals(0x147299, nyPixelLight.busy)
        assertEquals(0xF5F7FB, nyPixelLight.onFill)

        for (t in listOf(nyClassicDark, nyClassicLight, nyPixelDark, nyPixelLight)) {
            assertTrue(ColorMath.contrastRatio(t.ink, t.panel) >= 14.5)
            assertTrue(ColorMath.contrastRatio(t.secondaryInk, t.panel) >= 7.5)
            assertTrue(ColorMath.contrastRatio(t.signal, t.panel) >= 8.4)
            assertTrue(ColorMath.contrastRatio(t.onFill, t.fill) >= 8.8)
        }

        val nyDecorOnly = PaletteCatalog.resolve(
            look = InterfaceLook.Pixel,
            dark = true,
            darkId = DarkPaletteId.MidnightSlate,
            activeHoliday = HolidayTheme.NewYear,
            decorationsOnly = true,
        )
        assertEquals(0x0E1621, nyDecorOnly.base)
        assertEquals(0x4EA4F6, nyDecorOnly.signal)
    }

    @Test
    fun customPaletteJsonRoundTripAndMalformedFallback() {
        val original = CustomPalette(
            base = "winterFrost",
            accent = "#C82834",
            ground = "#F5F8FC",
            chrome = "#EBF1F8",
            said = "#FCECEF",
        )
        val encoded = original.encode()
        assertEquals(original, CustomPalette.decode(encoded))
        assertNull(CustomPalette.decode(null))
        assertNull(CustomPalette.decode(""))
        assertNull(CustomPalette.decode("{invalid json"))

        val seeded = CustomPalette.fromPreset(dark = true, presetId = "midnightSlate")
        assertEquals("midnightSlate", seeded.base)
        assertEquals("#4EA4F6", seeded.accent)
        assertEquals("#0E1621", seeded.ground)
        assertNotNull(CustomPalette.decode(seeded.encode()))
    }

    @Test
    fun deriveCustomEnforcesWcagAaContrastOnExtremeInputs() {
        // Extreme Light input: neon yellow accent (#FFFF00) on pure white (#FFFFFF).
        val yellowOnWhite = CustomPalette(
            base = "default",
            accent = "#FFFF00",
            ground = "#FFFFFF",
            chrome = "#F2F2F7",
            said = "#FFFDE0",
        )
        val lightTokens = PaletteCatalog.deriveCustom(InterfaceLook.Classic, dark = false, yellowOnWhite)
        assertTrue(lightTokens.accentAdjusted, "yellow on white must trigger WCAG AA auto-clamping")
        assertNotEquals(0xFFFF00, lightTokens.signal)
        assertTrue(ColorMath.contrastRatio(lightTokens.signal, lightTokens.panel) >= 4.5)
        assertTrue(ColorMath.contrastRatio(lightTokens.signal, lightTokens.base) >= 4.5)
        assertTrue(ColorMath.contrastRatio(lightTokens.ink, lightTokens.panel) >= 7.0)
        assertTrue(ColorMath.contrastRatio(lightTokens.secondaryInk, lightTokens.panel) >= 4.5)
        assertTrue(ColorMath.contrastRatio(lightTokens.inkDim, lightTokens.panel) >= 3.5)
        assertTrue(ColorMath.contrastRatio(lightTokens.onFill, lightTokens.fill) >= 4.5)

        // Extreme Dark input: near-black accent (#111111) on OLED black (#000000).
        val blackOnBlack = CustomPalette(
            base = "oledBlack",
            accent = "#111111",
            ground = "#000000",
            chrome = "#0C0C0E",
            said = "#1A1A22",
        )
        val darkTokens = PaletteCatalog.deriveCustom(InterfaceLook.Classic, dark = true, blackOnBlack)
        assertTrue(darkTokens.accentAdjusted, "near-black on OLED black must trigger WCAG AA auto-clamping")
        assertNotEquals(0x111111, darkTokens.signal)
        assertTrue(ColorMath.contrastRatio(darkTokens.signal, darkTokens.panel) >= 4.5)
        assertTrue(ColorMath.contrastRatio(darkTokens.signal, darkTokens.base) >= 4.5)
        assertTrue(ColorMath.contrastRatio(darkTokens.ink, darkTokens.panel) >= 7.0)
        assertTrue(ColorMath.contrastRatio(darkTokens.secondaryInk, darkTokens.panel) >= 4.5)
        assertTrue(ColorMath.contrastRatio(darkTokens.inkDim, darkTokens.panel) >= 3.5)

        // Extreme Pale Gray accent (#E5E5EA) on Winter Frost ground (#F5F8FC).
        val paleOnFrost = CustomPalette(
            base = "winterFrost",
            accent = "#E5E5EA",
            ground = "#F5F8FC",
            chrome = "#EBF1F8",
            said = "#E8EFF7",
        )
        val paleTokens = PaletteCatalog.deriveCustom(InterfaceLook.Pixel, dark = false, paleOnFrost)
        assertTrue(paleTokens.accentAdjusted)
        assertTrue(ColorMath.contrastRatio(paleTokens.signal, paleTokens.panel) >= 4.5)
        assertTrue(ColorMath.contrastRatio(paleTokens.signal, paleTokens.base) >= 4.5)

        // Well-contrasted custom accent passes through unadjusted.
        val goodCustom = CustomPalette.fromPreset(dark = false, presetId = "winterFrost")
        val goodTokens = PaletteCatalog.deriveCustom(InterfaceLook.Classic, dark = false, goodCustom)
        assertFalse(goodTokens.accentAdjusted)
        assertEquals(0x1D6CE0, goodTokens.signal)
    }
}
