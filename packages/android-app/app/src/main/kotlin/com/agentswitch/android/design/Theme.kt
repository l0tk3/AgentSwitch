package com.agentswitch.android.design

import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.LocalContentColor
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ProvideTextStyle
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.ReadOnlyComposable
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.agentswitch.kit.design.HolidayTheme
import com.agentswitch.kit.design.InterfaceLook
import com.agentswitch.kit.design.PaletteCatalog
import com.agentswitch.kit.design.PaletteTokens

// The shared look (docs/ui-v0.md §7, visual language v1): pixel / character / signal, restrained. One signal colour
// (pink #E0106E / #FF2E88) for selection, the brand mark and the primary button; status colours only for status,
// always with a shape or a word; square corners and 1 px lines outside the system's own controls.
// In the classic look (§8) the same names give a standard app's values: blue for the signal, the usual status
// colours, grouped grounds, round corners.
//
// Presets, custom palettes & holiday themes (#5564) all resolve into this exact flat token set; raw terminal ANSI
// colours are never affected.

/** Every colour of the interface in one look and one of light or dark. */
@Immutable
class Palette(
    val dark: Boolean,
    val signal: Color,
    /** At work: cyan; the accent in the classic look (one colour for what is yours to see moving). */
    val busy: Color,
    val waiting: Color,
    val done: Color,
    val failed: Color,
    /** The page under the conversation and a task: black, or paper in light mode. */
    val base: Color,
    val ink: Color,
    val inkDim: Color,
    /** §7.3's 次 (second ink): what is read second; the lower edge of a solid key cap, and the cap while pressed. */
    val secondaryInk: Color,
    /** 1 px lines: card frames, rules. */
    val line: Color,
    /** Secondary raised box (chips, dark segmented pills). */
    val raised: Color,
    /** A card's or a floating layer's own ground in the classic look (the pixel look frames them on the page's). */
    val panel: Color,
    val pixelShadow: Color,
    /** A group of rows that floats on the page (docs/ui-v0.md §9.2): the pixel look's deck — a step off the page, with a
     *  1 dp frame and a hard shadow (`deck()`); the classic look's card. */
    val deck: Color,
    /** The highest thinking level's own colour (docs/terminal-v0.md §1 “滑块”): violet, and the deeper blue its line begins in. */
    val top: Color,
    val topDeep: Color,
    /** The primary button's fill: ink, with the page's colour on it; the signal colour only while pressed (§7.2.3). */
    val fill: Color,
    /** What is written on the primary button's fill. */
    val onFill: Color,
    /** Secondary chrome / sidebar surface (#5564). */
    val chrome: Color = panel,
    /** User's own message bubble ground (#5564). */
    val said: Color = raised,
) {
    /** Code's ground: a wash of ink, so a block or a span stands out on the page and in your raised box alike. */
    val code: Color get() = ink.copy(alpha = 0.07f)

    companion object {
        private fun rgb(value: Int) = Color(0xFF000000 or (value.toLong() and 0xFFFFFF))

        fun fromTokens(t: PaletteTokens): Palette = Palette(
            dark = t.dark,
            signal = rgb(t.signal),
            busy = rgb(t.busy),
            waiting = rgb(t.waiting),
            done = rgb(t.done),
            failed = rgb(t.failed),
            base = rgb(t.base),
            ink = rgb(t.ink),
            inkDim = rgb(t.inkDim),
            secondaryInk = rgb(t.secondaryInk),
            line = rgb(t.line),
            raised = rgb(t.raised),
            panel = rgb(t.panel),
            pixelShadow = rgb(t.pixelShadow),
            deck = rgb(t.deck),
            top = rgb(t.top),
            topDeep = rgb(t.topDeep),
            fill = rgb(t.fill),
            onFill = rgb(t.onFill),
            chrome = rgb(t.chrome),
            said = rgb(t.said),
        )

        val pixelDark: Palette = fromTokens(PaletteCatalog.pixelDarkDefault)
        val pixelLight: Palette = fromTokens(PaletteCatalog.pixelLightDefault)
        val classicDark: Palette = fromTokens(PaletteCatalog.classicDarkDefault)
        val classicLight: Palette = fromTokens(PaletteCatalog.classicLightDefault)

        val classicDarkChristmas: Palette = fromTokens(PaletteCatalog.classicDarkChristmas)
        val classicLightChristmas: Palette = fromTokens(PaletteCatalog.classicLightChristmas)
        val pixelDarkChristmas: Palette = fromTokens(PaletteCatalog.pixelDarkChristmas)
        val pixelLightChristmas: Palette = fromTokens(PaletteCatalog.pixelLightChristmas)

        val classicDarkNewYear: Palette = fromTokens(PaletteCatalog.classicDarkNewYear)
        val classicLightNewYear: Palette = fromTokens(PaletteCatalog.classicLightNewYear)
        val pixelDarkNewYear: Palette = fromTokens(PaletteCatalog.pixelDarkNewYear)
        val pixelLightNewYear: Palette = fromTokens(PaletteCatalog.pixelLightNewYear)

        fun of(look: InterfaceLook, dark: Boolean, christmas: Boolean = false): Palette = if (christmas) {
            if (look.isClassic) (if (dark) classicDarkChristmas else classicLightChristmas)
            else (if (dark) pixelDarkChristmas else pixelLightChristmas)
        } else {
            if (look.isClassic) (if (dark) classicDark else classicLight)
            else (if (dark) pixelDark else pixelLight)
        }

        fun resolve(
            look: InterfaceLook,
            dark: Boolean,
            lightId: com.agentswitch.kit.design.LightPaletteId = com.agentswitch.kit.design.LightPaletteId.Default,
            darkId: com.agentswitch.kit.design.DarkPaletteId = com.agentswitch.kit.design.DarkPaletteId.Default,
            customLight: com.agentswitch.kit.design.CustomPalette? = null,
            customDark: com.agentswitch.kit.design.CustomPalette? = null,
            activeHoliday: HolidayTheme = HolidayTheme.None,
            decorationsOnly: Boolean = false,
        ): Palette = fromTokens(
            PaletteCatalog.resolve(look, dark, lightId, darkId, customLight, customDark, activeHoliday, decorationsOnly),
        )
    }
}

val LocalPalette = staticCompositionLocalOf { Palette.pixelDark }

/** The look the views under this draw in (docs/ui-v0.md §8). */
val LocalLook = staticCompositionLocalOf { InterfaceLook.Classic }

/** Active seasonal holiday decorations on this subtree (`HolidayTheme.None` inside raw terminal screens). */
val LocalHoliday = staticCompositionLocalOf { HolidayTheme.None }

/** Whether Christmas holiday decorations are active on this subtree (always false inside raw terminal screens). */
val LocalChristmas = staticCompositionLocalOf { false }

object Theme {
    object Space {
        val xs = 4.dp
        val s = 8.dp
        val m = 12.dp
        val l = 16.dp
        val xl = 24.dp

        /** Between items of the conversation. */
        val item = 20.dp
    }

    /** Square everywhere outside the system's own controls (§7.2.1); round in the classic look (§8). */
    object Radius {
        val card: Dp @Composable @ReadOnlyComposable get() = if (LocalLook.current.isClassic) 12.dp else 0.dp
        val bubble: Dp @Composable @ReadOnlyComposable get() = if (LocalLook.current.isClassic) 17.dp else 0.dp
        val control: Dp @Composable @ReadOnlyComposable get() = if (LocalLook.current.isClassic) 8.dp else 0.dp
    }

    val palette: Palette @Composable @ReadOnlyComposable get() = LocalPalette.current
    val signal: Color @Composable @ReadOnlyComposable get() = LocalPalette.current.signal
    val busy: Color @Composable @ReadOnlyComposable get() = LocalPalette.current.busy
    val waiting: Color @Composable @ReadOnlyComposable get() = LocalPalette.current.waiting
    val done: Color @Composable @ReadOnlyComposable get() = LocalPalette.current.done
    val failed: Color @Composable @ReadOnlyComposable get() = LocalPalette.current.failed
    val base: Color @Composable @ReadOnlyComposable get() = LocalPalette.current.base
    val ink: Color @Composable @ReadOnlyComposable get() = LocalPalette.current.ink
    val inkDim: Color @Composable @ReadOnlyComposable get() = LocalPalette.current.inkDim
    val secondaryInk: Color @Composable @ReadOnlyComposable get() = LocalPalette.current.secondaryInk
    val line: Color @Composable @ReadOnlyComposable get() = LocalPalette.current.line
    val raised: Color @Composable @ReadOnlyComposable get() = LocalPalette.current.raised
    val panel: Color @Composable @ReadOnlyComposable get() = LocalPalette.current.panel
    val chrome: Color @Composable @ReadOnlyComposable get() = LocalPalette.current.chrome
    val said: Color @Composable @ReadOnlyComposable get() = LocalPalette.current.said
    val code: Color @Composable @ReadOnlyComposable get() = LocalPalette.current.code
    val pixelShadow: Color @Composable @ReadOnlyComposable get() = LocalPalette.current.pixelShadow
    val deck: Color @Composable @ReadOnlyComposable get() = LocalPalette.current.deck
    val top: Color @Composable @ReadOnlyComposable get() = LocalPalette.current.top
    val topDeep: Color @Composable @ReadOnlyComposable get() = LocalPalette.current.topDeep
    val fill: Color @Composable @ReadOnlyComposable get() = LocalPalette.current.fill
    val onFill: Color @Composable @ReadOnlyComposable get() = LocalPalette.current.onFill

    /** Whether the page is drawn dark. */
    val isDark: Boolean @Composable @ReadOnlyComposable get() = LocalPalette.current.dark

    /** Active seasonal holiday decorations on this subtree. */
    val holiday: HolidayTheme @Composable @ReadOnlyComposable get() = LocalHoliday.current

    /** Whether any seasonal holiday decorations (Christmas, New Year's Day, ...) are currently active. */
    val hasHolidayDecor: Boolean @Composable @ReadOnlyComposable get() = LocalHoliday.current != HolidayTheme.None || LocalChristmas.current

    /** Whether Christmas decorations are currently active. */
    val isChristmas: Boolean @Composable @ReadOnlyComposable get() = LocalHoliday.current == HolidayTheme.Christmas || (LocalHoliday.current == HolidayTheme.None && LocalChristmas.current)

    /** Whether New Year's Day decorations are currently active. */
    val isNewYear: Boolean @Composable @ReadOnlyComposable get() = LocalHoliday.current == HolidayTheme.NewYear
}

/** A colour by its 24-bit value, as the kit's pictures give theirs. */
fun colorOf(rgb: Int): Color = Color(0xFF000000 or (rgb.toLong() and 0xFFFFFF))
fun colorOf(rgb: Long): Color = Color(0xFF000000 or (rgb and 0xFFFFFF))

/**
 * The root of a screen: the look's colours handed down, and the system's own controls (switches, dialogs, text
 * fields' cursors) tinted to match — the signal colour is theirs to select with, nothing else of Material shows through.
 * `dark`: the system's choice unless a page fixes it (a terminal's screen is always dark, docs/ui-v0.md §3b).
 */
@Composable
fun AgentSwitchTheme(
    look: InterfaceLook,
    dark: Boolean = isSystemInDarkTheme(),
    christmas: Boolean = false,
    holiday: HolidayTheme = if (christmas) HolidayTheme.Christmas else HolidayTheme.None,
    palette: Palette = Palette.resolve(look, dark, activeHoliday = holiday),
    content: @Composable () -> Unit,
) {
    val scheme = if (dark) {
        darkColorScheme(
            primary = palette.signal, onPrimary = palette.onFill, secondary = palette.ink, onSecondary = palette.base,
            background = palette.base, onBackground = palette.ink, surface = palette.base, onSurface = palette.ink,
            surfaceVariant = palette.raised, onSurfaceVariant = palette.secondaryInk, outline = palette.line, outlineVariant = palette.line,
            error = palette.failed, surfaceContainer = palette.raised, surfaceContainerHigh = palette.raised, surfaceContainerHighest = palette.raised,
            surfaceContainerLow = palette.panel, surfaceContainerLowest = palette.base, primaryContainer = palette.raised, onPrimaryContainer = palette.ink,
            secondaryContainer = palette.raised, onSecondaryContainer = palette.ink,
        )
    } else {
        lightColorScheme(
            primary = palette.signal, onPrimary = palette.onFill, secondary = palette.ink, onSecondary = palette.base,
            background = palette.base, onBackground = palette.ink, surface = palette.base, onSurface = palette.ink,
            surfaceVariant = palette.raised, onSurfaceVariant = palette.secondaryInk, outline = palette.line, outlineVariant = palette.line,
            error = palette.failed, surfaceContainer = palette.raised, surfaceContainerHigh = palette.raised, surfaceContainerHighest = palette.raised,
            surfaceContainerLow = palette.panel, surfaceContainerLowest = palette.base, primaryContainer = palette.raised, onPrimaryContainer = palette.ink,
            secondaryContainer = palette.raised, onSecondaryContainer = palette.ink,
        )
    }
    val effectiveHoliday = if (holiday != HolidayTheme.None) holiday else if (christmas) HolidayTheme.Christmas else HolidayTheme.None
    CompositionLocalProvider(
        LocalPalette provides palette,
        LocalLook provides look,
        LocalHoliday provides effectiveHoliday,
        LocalChristmas provides (effectiveHoliday == HolidayTheme.Christmas),
    ) {
        MaterialTheme(colorScheme = scheme) {
            CompositionLocalProvider(LocalContentColor provides palette.ink) {
                ProvideTextStyle(TextStyle(fontSize = 17.sp, color = palette.ink), content)
            }
        }
    }
}
