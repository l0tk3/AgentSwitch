package com.agentswitch.android.design

import androidx.compose.ui.graphics.Color
import com.agentswitch.kit.design.CustomPalette
import com.agentswitch.kit.design.DarkPaletteId
import com.agentswitch.kit.design.HolidayTheme
import com.agentswitch.kit.design.InterfaceLook
import com.agentswitch.kit.design.LightPaletteId
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotEquals
import kotlin.test.assertSame

class ChristmasThemeTest {
    @Test
    fun normalPalettesAreUnchangedWhenChristmasIsOff() {
        assertSame(Palette.classicDark, Palette.of(InterfaceLook.Classic, dark = true, christmas = false))
        assertSame(Palette.classicLight, Palette.of(InterfaceLook.Classic, dark = false, christmas = false))
        assertSame(Palette.pixelDark, Palette.of(InterfaceLook.Pixel, dark = true, christmas = false))
        assertSame(Palette.pixelLight, Palette.of(InterfaceLook.Pixel, dark = false, christmas = false))
    }

    @Test
    fun allFourChristmasPalettesMatchSpecColors() {
        val cd = Palette.of(InterfaceLook.Classic, dark = true, christmas = true)
        assertSame(Palette.classicDarkChristmas, cd)
        assertEquals(Color(0xFF0B110E), cd.base)
        assertEquals(Color(0xFF15201A), cd.panel)
        assertEquals(Color(0xFF1C2B23), cd.raised)
        assertEquals(Color(0xFF25342C), cd.line)
        assertEquals(Color(0xFFEEF2EE), cd.ink)
        assertEquals(Color(0xFFE5484D), cd.signal)
        assertEquals(Color(0xFF34C77B), cd.done)
        assertEquals(Color(0xFFF5B942), cd.waiting)

        val cl = Palette.of(InterfaceLook.Classic, dark = false, christmas = true)
        assertSame(Palette.classicLightChristmas, cl)
        assertEquals(Color(0xFFF5F8FC), cl.base)
        assertEquals(Color(0xFFFFFFFF), cl.panel)
        assertEquals(Color(0xFFE2EAF3), cl.raised)
        assertEquals(Color(0xFFCFDCE9), cl.line)
        assertEquals(Color(0xFF17202A), cl.ink)
        assertEquals(Color(0xFFC82834), cl.signal)
        assertEquals(Color(0xFF1E874B), cl.done)
        assertEquals(Color(0xFFC47F00), cl.waiting)

        val pd = Palette.of(InterfaceLook.Pixel, dark = true, christmas = true)
        assertSame(Palette.pixelDarkChristmas, pd)
        assertEquals(Color(0xFF050907), pd.base)
        assertEquals(Color(0xFF0E1612), pd.deck)
        assertEquals(Color(0xFF101A15), pd.panel)
        assertEquals(Color(0xFF24352B), pd.line)
        assertEquals(Color(0xFFFF4757), pd.signal)
        assertEquals(Color(0xFF5EE07E), pd.busy)
        assertEquals(Color(0xFF5EE07E), pd.done)

        val pl = Palette.of(InterfaceLook.Pixel, dark = false, christmas = true)
        assertSame(Palette.pixelLightChristmas, pl)
        assertEquals(Color(0xFFF3F7FB), pl.base)
        assertEquals(Color(0xFFE8EFF7), pl.deck)
        assertEquals(Color(0xFFF9FBFD), pl.panel)
        assertEquals(Color(0xFFC7D4E3), pl.line)
        assertEquals(Color(0xFFC81E38), pl.signal)
        assertEquals(Color(0xFF1E874B), pl.busy)
        assertEquals(Color(0xFF1E874B), pl.done)

        // Ensure Christmas palettes are distinct from default palettes.
        assertNotEquals(Palette.classicDark.signal, cd.signal)
        assertNotEquals(Palette.classicLight.signal, cl.signal)
        assertNotEquals(Palette.pixelDark.signal, pd.signal)
        assertNotEquals(Palette.pixelLight.signal, pl.signal)
    }

    @Test
    fun resolveMapsPresetsCustomAndDecorationsOnlyToComposePalette() {
        val frost = Palette.resolve(
            look = InterfaceLook.Classic,
            dark = false,
            lightId = LightPaletteId.WinterFrost,
            darkId = DarkPaletteId.MidnightSlate,
            activeHoliday = HolidayTheme.None,
            decorationsOnly = false,
        )
        assertEquals(Color(0xFFF5F8FC), frost.base)
        assertEquals(Color(0xFFEBF1F8), frost.chrome)
        assertEquals(Color(0xFFE8EFF7), frost.said)
        assertEquals(Color(0xFF1D6CE0), frost.signal)

        val midnightDecorOnly = Palette.resolve(
            look = InterfaceLook.Classic,
            dark = true,
            lightId = LightPaletteId.WinterFrost,
            darkId = DarkPaletteId.MidnightSlate,
            activeHoliday = HolidayTheme.Christmas,
            decorationsOnly = true,
        )
        assertEquals(Color(0xFF0E1621), midnightDecorOnly.base)
        assertEquals(Color(0xFF22364C), midnightDecorOnly.said)
        assertEquals(Color(0xFF4EA4F6), midnightDecorOnly.signal)

        val custom = CustomPalette(
            base = "lavenderCloud",
            accent = "#6D4AFF",
            ground = "#F7F5FC",
            chrome = "#EEEAF8",
            said = "#EBE5F7",
        )
        val resolvedCustom = Palette.resolve(
            look = InterfaceLook.Classic,
            dark = false,
            lightId = LightPaletteId.Custom,
            customLight = custom,
        )
        assertEquals(Color(0xFFF7F5FC), resolvedCustom.base)
        assertEquals(Color(0xFFEBE5F7), resolvedCustom.said)
        assertEquals(Color(0xFF6D4AFF), resolvedCustom.signal)

        // Sub-AA accent (#FFFF00 on #FFFFFF) is auto-clamped away from raw yellow.
        val clamped = Palette.resolve(
            look = InterfaceLook.Classic,
            dark = false,
            lightId = LightPaletteId.Custom,
            customLight = CustomPalette(
                base = "default",
                accent = "#FFFF00",
                ground = "#FFFFFF",
                chrome = "#F2F2F7",
                said = "#EBF3FF",
            ),
        )
        assertNotEquals(Color(0xFFFFFF00), clamped.signal)
    }
}
