package com.agentswitch.android.design

import androidx.compose.ui.graphics.Color
import com.agentswitch.kit.design.InterfaceLook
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
}
