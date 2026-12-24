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
import com.agentswitch.kit.design.InterfaceLook

// The shared look (docs/ui-v0.md §7, visual language v1): pixel / character / signal, restrained. One signal colour
// (pink #E0106E / #FF2E88) for selection, the brand mark and the primary button; status colours only for status,
// always with a shape or a word; square corners and 1 px lines outside the system's own controls.
// In the classic look (§8) the same names give a standard app's values: blue for the signal, the usual status
// colours, grouped grounds, round corners.
//
// The values are the iPhone app's (ios-app App/Sources/Design/Theme.swift), one for one: the two phones are one design.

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
    /** What you said: a raised box, not a coloured bubble (the signal colour is not for text backgrounds). */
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
) {
    /** Code's ground: a wash of ink, so a block or a span stands out on the page and in your raised box alike. */
    val code: Color get() = ink.copy(alpha = 0.07f)

    companion object {
        private fun rgb(value: Long) = Color(0xFF000000 or value)

        // Pixel v2 lifted dark/light contrast (matches Mac & iOS Theme.swift); Classic untouched.
        val pixelDark = Palette(
            dark = true, signal = rgb(0xFF2E88), busy = rgb(0x2EE6FF), waiting = rgb(0xFFB000), done = rgb(0x9BE22D), failed = rgb(0xFF4A3D),
            base = rgb(0x000000), ink = rgb(0xECEAE4), inkDim = rgb(0x7E7B75), secondaryInk = rgb(0xACA9A2), line = rgb(0x262524),
            // The grounds a step apart, as the Mac's (§9.2, user #621, #644): page #000, card #121212, deck #141414, raised #1F1F1F.
            raised = rgb(0x1F1F1F), panel = rgb(0x121212), pixelShadow = rgb(0x2C2A28), deck = rgb(0x141414), top = rgb(0xA98BFF), topDeep = rgb(0x4B4FE0),
            fill = rgb(0xECEAE4), onFill = rgb(0x000000),
        )
        val pixelLight = Palette(
            dark = false, signal = rgb(0xE0106E), busy = rgb(0x0086A8), waiting = rgb(0xC27400), done = rgb(0x3F8F00), failed = rgb(0xD7261B),
            // Near white with a little warmth, lifted secondary/dim contrast for >= 4.5:1 legibility.
            base = rgb(0xFAF9F6), ink = rgb(0x151413), inkDim = rgb(0x6E6960), secondaryInk = rgb(0x524E48), line = rgb(0xDCD8CF),
            raised = rgb(0xEAE7E0), panel = rgb(0xF3F1EC), pixelShadow = rgb(0xCFC9BC), deck = rgb(0xF2F0EB), top = rgb(0x7A3CF0), topDeep = rgb(0x3B3FD8),
            fill = rgb(0x151413), onFill = rgb(0xFAF9F6),
        )
        val classicDark = Palette(
            dark = true, signal = rgb(0x0A84FF), busy = rgb(0x0A84FF), waiting = rgb(0xFF9F0A), done = rgb(0x30D158), failed = rgb(0xFF453A),
            base = rgb(0x000000), ink = rgb(0xF2F2F7), inkDim = rgb(0x6C6C72), secondaryInk = rgb(0xA2A2A8), line = rgb(0x38383A),
            raised = rgb(0x2C2C2E), panel = rgb(0x1C1C1E), pixelShadow = rgb(0x2C2A28), deck = rgb(0x1C1C1E), top = rgb(0xA58BFF), topDeep = rgb(0x3D4BE0),
            fill = rgb(0x0A84FF), onFill = rgb(0xFFFFFF),
        )
        val classicLight = Palette(
            dark = false, signal = rgb(0x007AFF), busy = rgb(0x007AFF), waiting = rgb(0xFF9500), done = rgb(0x34C759), failed = rgb(0xFF3B30),
            base = rgb(0xF2F2F7), ink = rgb(0x1D1D1F), inkDim = rgb(0x6E6E73), secondaryInk = rgb(0x4A4A4F), line = rgb(0xDCDCE0),
            raised = rgb(0xE9E9EB), panel = rgb(0xFFFFFF), pixelShadow = rgb(0xCFC9BC), deck = rgb(0xFFFFFF), top = rgb(0x8E5CF7), topDeep = rgb(0x2F3DC8),
            fill = rgb(0x007AFF), onFill = rgb(0xFFFFFF),
        )

        // Christmas holiday palettes (Classic/Pixel × Light/Dark; mirrors Mac christmas-theme-spec.md, terminal ANSI untouched).
        val classicDarkChristmas = Palette(
            dark = true, signal = rgb(0xE5484D), busy = rgb(0xE5484D), waiting = rgb(0xF5B942), done = rgb(0x34C77B), failed = rgb(0xFF5A36),
            base = rgb(0x0B110E), ink = rgb(0xEEF2EE), inkDim = rgb(0x73877A), secondaryInk = rgb(0xA0B2A6), line = rgb(0x25342C),
            raised = rgb(0x1C2B23), panel = rgb(0x15201A), pixelShadow = rgb(0x0D1510), deck = rgb(0x15201A), top = rgb(0xA58BFF), topDeep = rgb(0x3D4BE0),
            fill = rgb(0xE5484D), onFill = rgb(0xFFFFFF),
        )
        val classicLightChristmas = Palette(
            dark = false, signal = rgb(0xC82834), busy = rgb(0xC82834), waiting = rgb(0xC47F00), done = rgb(0x1E874B), failed = rgb(0xD9381E),
            base = rgb(0xF5F8FC), ink = rgb(0x17202A), inkDim = rgb(0x6B7D90), secondaryInk = rgb(0x485869), line = rgb(0xCFDCE9),
            raised = rgb(0xE2EAF3), panel = rgb(0xFFFFFF), pixelShadow = rgb(0xBBC9DA), deck = rgb(0xFFFFFF), top = rgb(0x8E5CF7), topDeep = rgb(0x2F3DC8),
            fill = rgb(0xC82834), onFill = rgb(0xFFFFFF),
        )
        val pixelDarkChristmas = Palette(
            dark = true, signal = rgb(0xFF4757), busy = rgb(0x5EE07E), waiting = rgb(0xFFB000), done = rgb(0x5EE07E), failed = rgb(0xFF5A36),
            base = rgb(0x050907), ink = rgb(0xECEAE4), inkDim = rgb(0x73877A), secondaryInk = rgb(0xA0B2A6), line = rgb(0x24352B),
            raised = rgb(0x192720), panel = rgb(0x101A15), pixelShadow = rgb(0x0D1510), deck = rgb(0x0E1612), top = rgb(0xA98BFF), topDeep = rgb(0x4B4FE0),
            fill = rgb(0xECEAE4), onFill = rgb(0x050907),
        )
        val pixelLightChristmas = Palette(
            dark = false, signal = rgb(0xC81E38), busy = rgb(0x1E874B), waiting = rgb(0xB87000), done = rgb(0x1E874B), failed = rgb(0xD9381E),
            base = rgb(0xF3F7FB), ink = rgb(0x151B22), inkDim = rgb(0x697788), secondaryInk = rgb(0x485564), line = rgb(0xC7D4E3),
            raised = rgb(0xDFE8F2), panel = rgb(0xF9FBFD), pixelShadow = rgb(0xBBC9DA), deck = rgb(0xE8EFF7), top = rgb(0x7A3CF0), topDeep = rgb(0x3B3FD8),
            fill = rgb(0x151B22), onFill = rgb(0xF3F7FB),
        )

        fun of(look: InterfaceLook, dark: Boolean, christmas: Boolean = false): Palette = if (christmas) {
            if (look.isClassic) (if (dark) classicDarkChristmas else classicLightChristmas)
            else (if (dark) pixelDarkChristmas else pixelLightChristmas)
        } else {
            if (look.isClassic) (if (dark) classicDark else classicLight)
            else (if (dark) pixelDark else pixelLight)
        }
    }
}

val LocalPalette = staticCompositionLocalOf { Palette.pixelDark }

/** The look the views under this draw in (docs/ui-v0.md §8). */
val LocalLook = staticCompositionLocalOf { InterfaceLook.Classic }

/** Whether the Christmas holiday theme is active on this subtree (always false inside raw terminal screens). */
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
    val code: Color @Composable @ReadOnlyComposable get() = LocalPalette.current.code
    val pixelShadow: Color @Composable @ReadOnlyComposable get() = LocalPalette.current.pixelShadow
    val deck: Color @Composable @ReadOnlyComposable get() = LocalPalette.current.deck
    val top: Color @Composable @ReadOnlyComposable get() = LocalPalette.current.top
    val topDeep: Color @Composable @ReadOnlyComposable get() = LocalPalette.current.topDeep
    val fill: Color @Composable @ReadOnlyComposable get() = LocalPalette.current.fill
    val onFill: Color @Composable @ReadOnlyComposable get() = LocalPalette.current.onFill

    /** Whether the page is drawn dark. */
    val isDark: Boolean @Composable @ReadOnlyComposable get() = LocalPalette.current.dark

    /** Whether the Christmas theme is currently active. */
    val isChristmas: Boolean @Composable @ReadOnlyComposable get() = LocalChristmas.current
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
fun AgentSwitchTheme(look: InterfaceLook, dark: Boolean = isSystemInDarkTheme(), christmas: Boolean = false, content: @Composable () -> Unit) {
    val palette = Palette.of(look, dark, christmas)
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
            primary = palette.signal, onPrimary = Color.White, secondary = palette.ink, onSecondary = palette.base,
            background = palette.base, onBackground = palette.ink, surface = palette.base, onSurface = palette.ink,
            surfaceVariant = palette.raised, onSurfaceVariant = palette.secondaryInk, outline = palette.line, outlineVariant = palette.line,
            error = palette.failed, surfaceContainer = palette.raised, surfaceContainerHigh = palette.raised, surfaceContainerHighest = palette.raised,
            surfaceContainerLow = palette.panel, surfaceContainerLowest = palette.base, primaryContainer = palette.raised, onPrimaryContainer = palette.ink,
            secondaryContainer = palette.raised, onSecondaryContainer = palette.ink,
        )
    }
    CompositionLocalProvider(LocalPalette provides palette, LocalLook provides look, LocalChristmas provides christmas) {
        MaterialTheme(colorScheme = scheme) {
            CompositionLocalProvider(LocalContentColor provides palette.ink) {
                ProvideTextStyle(TextStyle(fontSize = 17.sp, color = palette.ink), content)
            }
        }
    }
}
