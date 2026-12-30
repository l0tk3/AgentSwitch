package com.agentswitch.kit

import com.agentswitch.kit.design.PixelArt
import com.agentswitch.kit.design.PixelIcon
import com.agentswitch.kit.live.ShadedSprite
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertTrue

class PixelIconsTests {
    @Test
    fun testAll92IconsHaveValidV3EvenGridsAndAllowedGlyphs() {
        assertEquals(92, PixelIcon.all.size, "Expected 92 PixelIcon entries (78 Mac v3 + 14 mobile)")
        val allowed = setOf('.', '#', ':')
        val allowedSizes = setOf(14 to 14, 18 to 18, 22 to 22, 26 to 26)
        val counts = mutableMapOf<Pair<Int, Int>, Int>()
        for ((name, icon) in PixelIcon.all) {
            assertTrue(icon.rows.isNotEmpty(), "$name must not be empty")
            val w = icon.width
            val h = icon.height
            assertTrue((w to h) in allowedSizes, "$name dimensions out of v3 spec ($w x $h)")
            assertTrue(w % 2 == 0 && h % 2 == 0, "$name must use an even v3 grid ($w x $h)")
            assertTrue(icon.rows.all { it.length == w }, "$name must be rectangular")
            assertTrue(icon.rows.all { row -> row.all { it in allowed } }, "$name must use only '.', '#', ':'")
            assertTrue(icon.cells.isNotEmpty(), "$name must have at least one lit cell")
            counts[w to h] = (counts[w to h] ?: 0) + 1
        }
        // Exact v3 tier distribution: 19 Tier A (26x26), 67 Tier B/Settings/Agents/Mobile (22x22), 4 Chevrons (14x14), 2 Micro (18x18).
        assertEquals(19, counts[26 to 26], "Expected 19 Tier A 26x26 icons")
        assertEquals(67, counts[22 to 22], "Expected 67 Tier B/Settings/Agents/Mobile 22x22 icons")
        assertEquals(4, counts[14 to 14], "Expected 4 14x14 chevron icons")
        assertEquals(2, counts[18 to 18], "Expected 2 18x18 micro icons (hash, at)")
    }

    @Test
    fun testTierTargetDpHalvedForV3ZeroVisualBloat() {
        assertEquals(0.85, PixelIcon.Tier.Nav.targetDp)
        assertEquals(0.675, PixelIcon.Tier.Bar.targetDp)
        assertEquals(0.575, PixelIcon.Tier.Inline.targetDp)
        assertEquals(0.58, PixelIcon.Tier.Micro.targetDp)
        assertEquals(1.325, PixelIcon.Tier.Hero.targetDp)
        // Visual dp size at 320/420/480/560dpi stays compact with zero bloat and avoids integer-px rounding cliffs (#6550).
        for (density in listOf(2f, 2.625f, 3f, 3.5f)) {
            val navDp = PixelIcon.terminals.width * PixelIcon.cellPx(density, PixelIcon.Tier.Nav.targetDp) / density
            val inlineDp = PixelIcon.agentClaude.width * PixelIcon.cellPx(density, PixelIcon.Tier.Inline.targetDp) / density
            val microChevronDp = PixelIcon.chevronRight.width * PixelIcon.cellPx(density, PixelIcon.Tier.Micro.targetDp) / density
            assertTrue(navDp in 19f..26.5f, "Nav dp out of expected range at density=$density: $navDp")
            assertTrue(inlineDp in 11f..17f, "Inline agent dp out of expected range at density=$density: $inlineDp")
            assertTrue(microChevronDp in 7f..11f, "Micro chevron dp out of expected range at density=$density: $microChevronDp")
        }
    }

    @Test
    fun testAllSixAgentsMapToMonochromeCLIMarks() {
        val harnesses = listOf("claude-code", "codex", "opencode", "pi", "grok", "agy")
        val marks = harnesses.map { h -> assertNotNull(PixelIcon.agent(h), "Missing mark for $h") }
        assertEquals(6, marks.toSet().size, "Each CLI agent must have a distinct pixel mark")
        for (h in harnesses) {
            assertEquals(PixelIcon.agent(h), PixelIcon.standing(PixelArt.agents.getValue(h)))
            assertEquals(PixelIcon.agent(h), PixelIcon.forShaded(ShadedSprite.agents.getValue(h)))
        }
    }

    @Test
    fun testMobileSymbolsAndShadedSpritesMapCleanly() {
        for (sym in listOf("wifi.slash", "camera", "photo", "qrcode", "trash", "square.and.arrow.up", "keyboard", "keyboard.chevron.compact.down", "pause.fill", "hand.raised.fill")) {
            assertNotNull(PixelIcon.forSymbol(sym), "Missing symbol mapping for $sym")
        }
        assertEquals(PixelIcon.terminals, PixelIcon.forShaded(ShadedSprite.terminals))
        assertEquals(PixelIcon.dispatch, PixelIcon.forShaded(ShadedSprite.dispatch))
        assertEquals(PixelIcon.browser, PixelIcon.forShaded(ShadedSprite.browser))
        assertEquals(PixelIcon.settings, PixelIcon.forShaded(ShadedSprite.settings))
        assertEquals(PixelIcon.lock, PixelIcon.forShaded(ShadedSprite.lock))
        assertEquals(PixelIcon.share, PixelIcon.standing(PixelArt.share))
        assertEquals(PixelIcon.trash, PixelIcon.standing(PixelArt.trash))
    }

    @Test
    fun testPhysicalPixelSnappingIsWholePositivePixels() {
        for (density in listOf(1f, 2f, 2.625f, 3f, 3.5f)) {
            for (tier in PixelIcon.Tier.entries) {
                val px = PixelIcon.cellPx(density, tier.targetDp)
                assertTrue(px >= 1f && px == kotlin.math.floor(px), "Expected integer px >= 1 at density=$density tier=$tier, got $px")
            }
        }
    }
}
