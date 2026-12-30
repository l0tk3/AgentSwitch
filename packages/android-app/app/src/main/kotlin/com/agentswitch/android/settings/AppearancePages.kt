package com.agentswitch.android.settings

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.RectangleShape
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.agentswitch.android.LocalSettings
import com.agentswitch.android.design.BarBack
import com.agentswitch.android.design.BarWord
import com.agentswitch.android.design.FormPage
import com.agentswitch.android.design.FormRow
import com.agentswitch.android.design.FormSection
import com.agentswitch.android.design.LocalLook
import com.agentswitch.android.design.Theme
import com.agentswitch.android.design.drawFourPointStar
import com.agentswitch.android.design.buttonWord
import com.agentswitch.android.design.code
import com.agentswitch.android.design.colorOf
import com.agentswitch.android.design.lookShape
import com.agentswitch.android.design.mono
import com.agentswitch.android.design.plain
import com.agentswitch.android.rememberBack
import com.agentswitch.kit.design.ColorMath
import com.agentswitch.kit.design.CustomPalette
import com.agentswitch.kit.design.DarkPaletteId
import com.agentswitch.kit.design.HolidayTheme
import com.agentswitch.kit.design.LightPaletteId
import com.agentswitch.kit.design.PaletteCatalog
import com.agentswitch.kit.design.PaletteTokens
import java.util.Locale
import kotlin.math.PI
import kotlin.math.cos
import kotlin.math.min
import kotlin.math.sin

// Appearance subpages (#5564): Light/Dark Color Palette Picker, Telegram-style 4-slot Custom Palette Editor
// with live WCAG AA contrast guard, and extensible Holiday Themes page.

/** Compact tri-tone preview swatch showing ground, chrome strip, and accent color. */
@Composable
internal fun PaletteSwatchChip(
    tokens: PaletteTokens,
    modifier: Modifier = Modifier,
    size: Dp = 24.dp,
) {
    val classic = LocalLook.current.isClassic
    val shape = if (classic) RoundedCornerShape(6.dp) else RectangleShape
    val ground = colorOf(tokens.base)
    val chrome = colorOf(tokens.chrome)
    val accent = colorOf(tokens.signal)
    val border = colorOf(tokens.line)
    Canvas(
        modifier
            .size(size)
            .clip(shape)
            .border(1.dp, border, shape),
    ) {
        val w = this.size.width
        val h = this.size.height
        // Top-left ground, bottom-left chrome strip, right 38% accent stripe.
        val splitX = w * 0.62f
        val splitY = h * 0.64f
        drawRect(ground, Offset.Zero, Size(splitX, splitY))
        drawRect(chrome, Offset(0f, splitY), Size(splitX, h - splitY))
        drawRect(accent, Offset(splitX, 0f), Size(w - splitX, h))
    }
}

/** Live compact AgentSwitch channel preview card rendered strictly in [tokens] (both Classic & Pixel). */
@Composable
internal fun RoomMiniPreview(
    tokens: PaletteTokens,
    modifier: Modifier = Modifier,
    modeTag: String = if (tokens.dark) "Dark" else "Light",
) {
    val classic = LocalLook.current.isClassic
    val ground = colorOf(tokens.base)
    val chrome = colorOf(tokens.chrome)
    val panel = colorOf(tokens.panel)
    val raised = colorOf(tokens.raised)
    val said = colorOf(tokens.said)
    val line = colorOf(tokens.line)
    val ink = colorOf(tokens.ink)
    val ink2 = colorOf(tokens.secondaryInk)
    val inkDim = colorOf(tokens.inkDim)
    val accent = colorOf(tokens.signal)
    val fill = colorOf(tokens.fill)
    val onFill = colorOf(tokens.onFill)
    val shadow = colorOf(tokens.pixelShadow)

    val outerModifier = if (classic) {
        modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(14.dp))
            .background(ground)
            .border(1.dp, line, RoundedCornerShape(14.dp))
    } else {
        modifier
            .fillMaxWidth()
            .padding(end = 3.dp, bottom = 3.dp)
            .drawBehind { drawRect(shadow, Offset(3.dp.toPx(), 3.dp.toPx()), size) }
            .background(ground)
            .border(1.dp, line)
    }

    Column(outerModifier) {
        // Mini channel header bar using chrome surface.
        Row(
            Modifier
                .fillMaxWidth()
                .background(chrome)
                .padding(horizontal = 12.dp, vertical = 8.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            Box(
                Modifier
                    .size(7.dp)
                    .background(colorOf(tokens.done), if (classic) CircleShape else RectangleShape),
            )
            Text(
                "# AgentSwitch",
                Modifier.weight(1f),
                color = ink,
                style = if (classic) plain(13, FontWeight.SemiBold) else mono(12, FontWeight.SemiBold),
                maxLines = 1,
            )
            Text(
                modeTag,
                color = ink2,
                style = mono(11),
                maxLines = 1,
            )
        }
        Box(Modifier.fillMaxWidth().height(1.dp).background(line))

        Column(
            Modifier.fillMaxWidth().padding(12.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            // Incoming agent message card on panel surface with @mention tinted in accent.
            Column(
                Modifier
                    .fillMaxWidth(0.88f)
                    .background(panel, lookShape(11.dp))
                    .border(1.dp, line, lookShape(11.dp))
                    .padding(horizontal = 10.dp, vertical = 8.dp),
                verticalArrangement = Arrangement.spacedBy(4.dp),
            ) {
                Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
                    Text(
                        "claude",
                        color = accent,
                        style = if (classic) plain(12, FontWeight.SemiBold) else mono(11, FontWeight.SemiBold),
                    )
                    Text("14:02", color = inkDim, style = mono(10))
                }
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                    Text(
                        "Ready for",
                        color = ink,
                        style = plain(13),
                        maxLines = 1,
                    )
                    Box(
                        Modifier
                            .background(accent.copy(alpha = if (tokens.dark) 0.22f else 0.13f), lookShape(5.dp))
                            .padding(horizontal = 5.dp, vertical = 1.dp),
                    ) {
                        Text("@you", color = accent, style = mono(11, FontWeight.SemiBold), maxLines = 1)
                    }
                    Text(
                        "to review.",
                        color = ink,
                        style = plain(13),
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }

            // Outgoing user message bubble on said surface.
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.End) {
                Box(
                    Modifier
                        .background(said, lookShape(11.dp))
                        .border(1.dp, line.copy(alpha = 0.7f), lookShape(11.dp))
                        .padding(horizontal = 10.dp, vertical = 7.dp),
                ) {
                    Text(
                        "Looks crisp — ship it!",
                        color = ink,
                        style = plain(13),
                        maxLines = 1,
                    )
                }
            }

            // Mini primary & secondary action controls.
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                Box(
                    Modifier
                        .background(fill, lookShape(7.dp))
                        .padding(horizontal = 10.dp, vertical = 4.dp),
                ) {
                    Text(
                        buttonWord("Allow"),
                        color = onFill,
                        style = if (classic) plain(12, FontWeight.SemiBold) else mono(11, FontWeight.SemiBold),
                        maxLines = 1,
                    )
                }
                Box(
                    Modifier
                        .background(raised, lookShape(7.dp))
                        .border(1.dp, line, lookShape(7.dp))
                        .padding(horizontal = 10.dp, vertical = 4.dp),
                ) {
                    Text(
                        "Details",
                        color = ink2,
                        style = if (classic) plain(12) else mono(11),
                        maxLines = 1,
                    )
                }
                Spacer(Modifier.weight(1f))
                Text(
                    "ANSI untouched",
                    color = inkDim,
                    style = mono(10),
                    maxLines = 1,
                )
            }
        }
    }
}

/** Settings › Appearance › Light Palette / Dark Palette picker page. */
@Composable
internal fun PalettePickerPage(dark: Boolean, open: (SettingsRoute) -> Unit) {
    val settings = LocalSettings.current
    val look = LocalLook.current
    val classic = look.isClassic

    val activeTokens = remember(
        look, dark, settings.lightPalette, settings.darkPalette,
        settings.customLightPalette, settings.customDarkPalette,
    ) {
        PaletteCatalog.resolve(
            look = look,
            dark = dark,
            lightId = settings.lightPalette,
            darkId = settings.darkPalette,
            customLight = settings.customLightPalette,
            customDark = settings.customDarkPalette,
            activeHoliday = HolidayTheme.None,
            decorationsOnly = true,
        )
    }
    val holidayOverridesPalette = settings.activeHoliday != HolidayTheme.None && !settings.holidayDecorationsOnly

    SettingsPage(
        title = if (dark) "Dark Palette" else "Light Palette",
        leading = { BarBack(rememberBack(), "Settings") },
    ) {
        RoomMiniPreview(
            tokens = activeTokens,
            modifier = Modifier.padding(top = 6.dp),
            modeTag = if (dark) settings.darkPalette.label else settings.lightPalette.label,
        )
        if (holidayOverridesPalette) {
            Text(
                "${settings.activeHoliday.displayName} holiday palette is currently active. Turn on Decorations Only under Holiday Themes to display this palette alongside seasonal decorations.",
                Modifier.padding(start = 6.dp, end = 6.dp, top = 8.dp),
                color = Theme.secondaryInk,
                style = plain(12),
            )
        }

        FormSection(if (dark) "Dark Presets" else "Light Presets") {
            if (!dark) {
                LightPaletteId.presets.forEachIndexed { idx, preset ->
                    val selected = settings.lightPalette == preset
                    val tokens = remember(preset, look) { PaletteCatalog.lightPreset(preset, look) }
                    PaletteOptionRow(
                        label = preset.label,
                        subtitle = preset.subtitle,
                        tokens = tokens,
                        selected = selected,
                        first = idx == 0,
                        classic = classic,
                        onClick = { settings.chooseLightPalette(preset) },
                    )
                }
            } else {
                DarkPaletteId.presets.forEachIndexed { idx, preset ->
                    val selected = settings.darkPalette == preset
                    val tokens = remember(preset, look) { PaletteCatalog.darkPreset(preset, look) }
                    PaletteOptionRow(
                        label = preset.label,
                        subtitle = preset.subtitle,
                        tokens = tokens,
                        selected = selected,
                        first = idx == 0,
                        classic = classic,
                        onClick = { settings.chooseDarkPalette(preset) },
                    )
                }
            }
        }

        val savedCustom = if (dark) settings.customDarkPalette else settings.customLightPalette
        FormSection("Custom", footer = "Raw terminal canvas & ANSI colors are never modified.") {
            if (savedCustom != null) {
                val customTokens = remember(savedCustom, look, dark) { PaletteCatalog.deriveCustom(look, dark, savedCustom) }
                val isCustomActive = if (dark) settings.darkPalette == DarkPaletteId.Custom else settings.lightPalette == LightPaletteId.Custom
                PaletteOptionRow(
                    label = "Custom",
                    subtitle = "Accent ${savedCustom.accent}",
                    tokens = customTokens,
                    selected = isCustomActive,
                    first = true,
                    classic = classic,
                    onClick = {
                        if (dark) settings.chooseDarkPalette(DarkPaletteId.Custom)
                        else settings.chooseLightPalette(LightPaletteId.Custom)
                    },
                )
            }
            NavRow(
                label = if (savedCustom != null) "Edit Custom Palette…" else "Customize Colors…",
                first = savedCustom == null,
                monoValue = false,
            ) { open(SettingsRoute.CustomPaletteEditor(dark)) }
        }
    }
}

@Composable
private fun PaletteOptionRow(
    label: String,
    subtitle: String,
    tokens: PaletteTokens,
    selected: Boolean,
    first: Boolean,
    classic: Boolean,
    onClick: () -> Unit,
) {
    FormRow(first = first, onClick = onClick) {
        PaletteSwatchChip(tokens, size = 28.dp)
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Text(
                label,
                color = Theme.ink,
                style = if (classic) plain(16, FontWeight.Medium) else mono(14, FontWeight.SemiBold),
                maxLines = 1,
            )
            Text(
                subtitle,
                color = Theme.secondaryInk,
                style = plain(12),
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        }
        if (classic) {
            if (selected) Text("✓", color = Theme.signal, style = plain(16, FontWeight.SemiBold))
        } else {
            Text(
                if (selected) "<x>" else "< >",
                color = if (selected) Theme.signal else Theme.inkDim,
                style = mono(13, if (selected) FontWeight.SemiBold else FontWeight.Normal),
            )
        }
    }
}

private enum class CustomSlot(val label: String, val caption: String) {
    Accent("Accent Color", "Buttons, @mentions & active states"),
    Ground("Canvas Ground", "Main page & chat background"),
    Chrome("Sidebar & Cards", "Headers, bars & secondary surfaces"),
    Said("My Message Tint", "Your outgoing message bubble"),
}

private val lightAccentSwatches = listOf(0x007AFF, 0x1D6CE0, 0xC2562A, 0x1E824C, 0x6D4AFF, 0xC82848, 0x0E7490, 0xB45309)
private val darkAccentSwatches = listOf(0x0A84FF, 0x34C77B, 0x4EA4F6, 0x76C4E8, 0xE8964A, 0x8E70FF, 0xFF4D6D, 0x2DD4BF)

private val lightGroundSwatches = listOf(0xF2F2F7, 0xF5F8FC, 0xFBF8F3, 0xF4F8F4, 0xF7F5FC, 0xFBF6F7, 0xF3F6F9, 0xFFFFFF)
private val darkGroundSwatches = listOf(0x000000, 0x0B110E, 0x0E1621, 0x161B24, 0x14110F, 0x111114, 0x12101A, 0x0D151B)

private val lightChromeSwatches = listOf(0xF1F2F6, 0xEBF1F8, 0xF3EDE2, 0xE8F0E8, 0xEEEAF8, 0xF4E9EC, 0xE9EEF4, 0xF6F6F6)
private val darkChromeSwatches = listOf(0x191A1E, 0x131C17, 0x17212B, 0x1E2532, 0x1E1916, 0x0C0C0E, 0x1B1726, 0x142029)

private val lightSaidSwatches = listOf(0xEBF3FF, 0xE8EFF7, 0xEFE7DA, 0xE5EFE7, 0xEBE5F7, 0xF4E7EA, 0xE3F2F7, 0xFEF3C7)
private val darkSaidSwatches = listOf(0x172435, 0x1A2821, 0x22364C, 0x293447, 0x2C2420, 0x1A1A22, 0x271E38, 0x172E36)

/** Telegram-style 4-slot Custom Palette Editor with live preview, HSL sliders & WCAG AA contrast guard. */
@Composable
internal fun CustomPaletteEditorPage(initialDark: Boolean) {
    val settings = LocalSettings.current
    val look = LocalLook.current
    val classic = look.isClassic
    val back = rememberBack()

    var editingDark by remember { mutableStateOf(initialDark) }
    var draftLight by remember {
        mutableStateOf(
            settings.customLightPalette
                ?: CustomPalette.fromPreset(false, settings.lightPalette.rawValue, look),
        )
    }
    var draftDark by remember {
        mutableStateOf(
            settings.customDarkPalette
                ?: CustomPalette.fromPreset(true, settings.darkPalette.rawValue, look),
        )
    }
    var activeSlot by remember { mutableStateOf(CustomSlot.Accent) }

    val draft = if (editingDark) draftDark else draftLight
    fun updateDraft(next: CustomPalette) {
        if (editingDark) draftDark = next else draftLight = next
    }

    val derived = remember(look, editingDark, draft) {
        PaletteCatalog.deriveCustom(look, editingDark, draft)
    }

    val textRatio = remember(derived) {
        min(
            ColorMath.contrastRatio(derived.ink, derived.panel),
            ColorMath.contrastRatio(derived.ink, derived.base),
        )
    }
    val accentRatio = remember(derived) {
        min(
            ColorMath.contrastRatio(derived.signal, derived.panel),
            ColorMath.contrastRatio(derived.signal, derived.base),
        )
    }

    fun slotHex(slot: CustomSlot): String = when (slot) {
        CustomSlot.Accent -> draft.accent
        CustomSlot.Ground -> draft.ground
        CustomSlot.Chrome -> draft.chrome
        CustomSlot.Said -> draft.said
    }

    fun setSlotRgb(slot: CustomSlot, rgb: Int) {
        val hex = ColorMath.formatHex(rgb)
        updateDraft(
            when (slot) {
                CustomSlot.Accent -> draft.copy(accent = hex)
                CustomSlot.Ground -> draft.copy(ground = hex)
                CustomSlot.Chrome -> draft.copy(chrome = hex)
                CustomSlot.Said -> draft.copy(said = hex)
            },
        )
    }

    val activeRgb = ColorMath.parseHex(slotHex(activeSlot)) ?: derived.signal
    val (hue, sat, light) = remember(activeRgb) { ColorMath.rgbToHsl(activeRgb) }
    val lightRange = remember(activeSlot, editingDark) {
        when (activeSlot) {
            CustomSlot.Accent -> 0.14..0.86
            CustomSlot.Ground -> if (editingDark) 0.00..0.22 else 0.86..0.99
            CustomSlot.Chrome -> if (editingDark) 0.04..0.26 else 0.82..0.97
            CustomSlot.Said -> if (editingDark) 0.08..0.32 else 0.82..0.97
        }
    }
    val quickSwatches = remember(activeSlot, editingDark) {
        when (activeSlot) {
            CustomSlot.Accent -> if (editingDark) darkAccentSwatches else lightAccentSwatches
            CustomSlot.Ground -> if (editingDark) darkGroundSwatches else lightGroundSwatches
            CustomSlot.Chrome -> if (editingDark) darkChromeSwatches else lightChromeSwatches
            CustomSlot.Said -> if (editingDark) darkSaidSwatches else lightSaidSwatches
        }
    }

    FormPage(
        title = "Custom Palette",
        leading = { BarWord("Cancel", back) },
        trailing = {
            BarWord(
                word = "Save",
                onClick = {
                    settings.saveCustomPalette(editingDark, draft)
                    back()
                },
                color = Theme.signal,
            )
        },
    ) {
        // Light / Dark editing mode toggle.
        FormSection {
            FormRow(first = true) {
                Segmented(
                    labels = listOf("Light Mode", "Dark Mode"),
                    selected = if (editingDark) 1 else 0,
                    onSelect = { editingDark = (it == 1) },
                )
            }
        }

        // Live preview rendered strictly in the derived custom palette.
        Spacer(Modifier.height(12.dp))
        RoomMiniPreview(
            tokens = derived,
            modeTag = if (editingDark) "Dark Preview" else "Light Preview",
        )

        // Live WCAG AA Contrast Guard badge.
        Column(
            Modifier
                .fillMaxWidth()
                .padding(top = 8.dp)
                .background(Theme.panel, lookShape(10.dp))
                .border(1.dp, Theme.line, lookShape(10.dp))
                .padding(horizontal = 12.dp, vertical = 9.dp),
            verticalArrangement = Arrangement.spacedBy(4.dp),
        ) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Box(
                    Modifier
                        .size(8.dp)
                        .background(Theme.done, if (classic) CircleShape else RectangleShape),
                )
                Text(
                    "WCAG AA",
                    color = Theme.done,
                    style = mono(11, FontWeight.SemiBold),
                )
                Spacer(Modifier.weight(1f))
                Text(
                    String.format(Locale.US, "Text %.1f:1 · Accent %.1f:1", textRatio, accentRatio),
                    color = Theme.secondaryInk,
                    style = code(11),
                )
            }
            if (derived.accentAdjusted) {
                Text(
                    "Accent auto-adjusted to ${ColorMath.formatHex(derived.signal)} for ≥ 4.5:1 readability",
                    color = Theme.waiting,
                    style = plain(12),
                )
            }
        }

        // Start from Preset horizontal selector.
        FormSection("Start from Preset") {
            Row(
                Modifier
                    .fillMaxWidth()
                    .horizontalScroll(rememberScrollState())
                    .padding(horizontal = 12.dp, vertical = 10.dp),
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                if (!editingDark) {
                    for (preset in LightPaletteId.presets) {
                        val tokens = remember(preset, look) { PaletteCatalog.lightPreset(preset, look) }
                        PresetSeedChip(
                            label = preset.label,
                            tokens = tokens,
                            selected = draft.base == preset.rawValue,
                            onClick = { updateDraft(CustomPalette.fromPreset(false, preset.rawValue, look)) },
                        )
                    }
                } else {
                    for (preset in DarkPaletteId.presets) {
                        val tokens = remember(preset, look) { PaletteCatalog.darkPreset(preset, look) }
                        PresetSeedChip(
                            label = preset.label,
                            tokens = tokens,
                            selected = draft.base == preset.rawValue,
                            onClick = { updateDraft(CustomPalette.fromPreset(true, preset.rawValue, look)) },
                        )
                    }
                }
            }
        }

        // 4 Color Slots selector (tap any slot to adjust it below).
        FormSection("Color Slots") {
            CustomSlot.entries.forEachIndexed { idx, slot ->
                val selected = activeSlot == slot
                val hex = slotHex(slot)
                val rgb = ColorMath.parseHex(hex) ?: derived.signal
                val displayColor = if (slot == CustomSlot.Accent) colorOf(derived.signal) else colorOf(rgb)
                FormRow(first = idx == 0, onClick = { activeSlot = slot }) {
                    Box(
                        Modifier
                            .size(26.dp)
                            .background(displayColor, if (classic) RoundedCornerShape(7.dp) else RectangleShape)
                            .border(
                                width = if (selected) 2.dp else 1.dp,
                                color = if (selected) Theme.signal else Theme.line,
                                shape = if (classic) RoundedCornerShape(7.dp) else RectangleShape,
                            ),
                    )
                    Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(1.dp)) {
                        Text(
                            slot.label,
                            color = if (selected) Theme.signal else Theme.ink,
                            style = if (classic) plain(15, if (selected) FontWeight.SemiBold else FontWeight.Normal) else mono(13, if (selected) FontWeight.SemiBold else FontWeight.Normal),
                            maxLines = 1,
                        )
                        Text(slot.caption, color = Theme.secondaryInk, style = plain(11), maxLines = 1, overflow = TextOverflow.Ellipsis)
                    }
                    Text(
                        hex,
                        color = if (selected) Theme.ink else Theme.secondaryInk,
                        style = code(12, if (selected) FontWeight.SemiBold else FontWeight.Normal),
                    )
                }
            }
        }

        // Live color tuner for the selected slot (8 quick swatches + Hue / Saturation / Lightness bars).
        FormSection("Adjust · ${activeSlot.label}") {
            Column(
                Modifier.fillMaxWidth().padding(horizontal = 14.dp, vertical = 12.dp),
                verticalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                Row(
                    Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    for (swatch in quickSwatches) {
                        val isPicked = (swatch and 0xFFFFFF) == (activeRgb and 0xFFFFFF)
                        val dotShape = if (classic) CircleShape else RectangleShape
                        Box(
                            Modifier
                                .size(28.dp)
                                .clip(dotShape)
                                .background(colorOf(swatch))
                                .border(
                                    width = if (isPicked) 2.5.dp else 1.dp,
                                    color = if (isPicked) Theme.ink else Theme.line,
                                    shape = dotShape,
                                )
                                .clickable(role = Role.RadioButton) { setSlotRgb(activeSlot, swatch) },
                        )
                    }
                }

                // Hue spectrum bar (0..360)
                val hueStops = remember {
                    listOf(
                        Color(0xFFFF3B30), Color(0xFFFFCC00), Color(0xFF34C759),
                        Color(0xFF00C7BE), Color(0xFF007AFF), Color(0xFFAF52DE), Color(0xFFFF3B30),
                    )
                }
                ColorBarSlider(
                    label = "Hue",
                    readout = "${hue.toInt()}°",
                    fraction = (hue / 360.0).toFloat(),
                    colors = hueStops,
                    thumbColor = colorOf(ColorMath.hslToRgb(hue, 0.85, 0.52)),
                    onFraction = { f ->
                        val nextSat = if (sat < 0.08) 0.45 else sat
                        val clampedL = light.coerceIn(lightRange.start, lightRange.endInclusive)
                        setSlotRgb(activeSlot, ColorMath.hslToRgb(f * 360.0, nextSat, clampedL))
                    },
                )

                // Saturation bar (0..1)
                val satColors = remember(hue, light) {
                    listOf(
                        colorOf(ColorMath.hslToRgb(hue, 0.0, light.coerceIn(0.18, 0.85))),
                        colorOf(ColorMath.hslToRgb(hue, 1.0, light.coerceIn(0.18, 0.85))),
                    )
                }
                ColorBarSlider(
                    label = "Saturation",
                    readout = "${(sat * 100).toInt()}%",
                    fraction = sat.toFloat(),
                    colors = satColors,
                    thumbColor = colorOf(activeRgb),
                    onFraction = { f ->
                        val clampedL = light.coerceIn(lightRange.start, lightRange.endInclusive)
                        setSlotRgb(activeSlot, ColorMath.hslToRgb(hue, f.toDouble(), clampedL))
                    },
                )

                // Lightness bar (mode-safe range)
                val span = (lightRange.endInclusive - lightRange.start).coerceAtLeast(0.05)
                val lFrac = ((light - lightRange.start) / span).toFloat().coerceIn(0f, 1f)
                val lightColors = remember(hue, sat, lightRange) {
                    listOf(
                        colorOf(ColorMath.hslToRgb(hue, sat, lightRange.start)),
                        colorOf(ColorMath.hslToRgb(hue, sat, (lightRange.start + lightRange.endInclusive) / 2.0)),
                        colorOf(ColorMath.hslToRgb(hue, sat, lightRange.endInclusive)),
                    )
                }
                ColorBarSlider(
                    label = "Brightness",
                    readout = "${(light * 100).toInt()}%",
                    fraction = lFrac,
                    colors = lightColors,
                    thumbColor = colorOf(activeRgb),
                    onFraction = { f ->
                        val nextL = lightRange.start + f * span
                        setSlotRgb(activeSlot, ColorMath.hslToRgb(hue, sat, nextL))
                    },
                )
            }
        }

        // Reset to Preset
        FormSection(footer = "Raw terminal canvas & ANSI colors are never modified.") {
            ActionRow(
                label = "Reset to Preset",
                first = true,
                color = Theme.failed,
            ) {
                updateDraft(CustomPalette.fromPreset(editingDark, draft.base, look))
            }
        }
        Spacer(Modifier.height(16.dp))
    }
}

@Composable
private fun PresetSeedChip(
    label: String,
    tokens: PaletteTokens,
    selected: Boolean,
    onClick: () -> Unit,
) {
    val classic = LocalLook.current.isClassic
    val shape = if (classic) RoundedCornerShape(9.dp) else RectangleShape
    Row(
        Modifier
            .clip(shape)
            .background(if (selected) Theme.signal.copy(alpha = 0.12f) else Theme.base)
            .border(if (selected) 1.5.dp else 1.dp, if (selected) Theme.signal else Theme.line, shape)
            .clickable(role = Role.RadioButton, onClick = onClick)
            .padding(horizontal = 10.dp, vertical = 7.dp),
        horizontalArrangement = Arrangement.spacedBy(7.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        PaletteSwatchChip(tokens, size = 16.dp)
        Text(
            label,
            color = if (selected) Theme.signal else Theme.ink,
            style = if (classic) plain(13, if (selected) FontWeight.SemiBold else FontWeight.Normal) else mono(12, if (selected) FontWeight.SemiBold else FontWeight.Normal),
            maxLines = 1,
        )
    }
}

@Composable
private fun ColorBarSlider(
    label: String,
    readout: String,
    fraction: Float,
    colors: List<Color>,
    thumbColor: Color,
    onFraction: (Float) -> Unit,
) {
    val classic = LocalLook.current.isClassic
    val border = Theme.line
    val thumbRim = Theme.ink
    var widthPx by remember { mutableStateOf(1f) }
    val padPx = with(LocalDensity.current) { 10.dp.toPx() }
    val latestOnFraction by rememberUpdatedState(onFraction)
    val clamped = fraction.coerceIn(0f, 1f)

    fun fractionFor(x: Float): Float {
        val usable = (widthPx - padPx * 2f).coerceAtLeast(1f)
        return ((x - padPx) / usable).coerceIn(0f, 1f)
    }

    Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            Text(label, Modifier.weight(1f), color = Theme.secondaryInk, style = mono(11, FontWeight.Medium))
            Text(readout, color = Theme.ink, style = code(11))
        }
        Box(
            Modifier
                .fillMaxWidth()
                .height(32.dp)
                .onSizeChanged { widthPx = it.width.toFloat().coerceAtLeast(1f) }
                .pointerInput(padPx) {
                    detectTapGestures { offset ->
                        latestOnFraction(fractionFor(offset.x))
                    }
                }
                .pointerInput(padPx) {
                    detectHorizontalDragGestures { change, _ ->
                        change.consume()
                        latestOnFraction(fractionFor(change.position.x))
                    }
                },
            contentAlignment = Alignment.Center,
        ) {
            Canvas(Modifier.fillMaxWidth().height(24.dp)) {
                val trackH = 12.dp.toPx()
                val padX = 10.dp.toPx()
                val usableW = (size.width - padX * 2f).coerceAtLeast(1f)
                val trackTop = (size.height - trackH) / 2f
                val brush = Brush.horizontalGradient(colors = colors, startX = padX, endX = padX + usableW)
                val radius = if (classic) CornerRadius(trackH / 2f, trackH / 2f) else CornerRadius.Zero
                drawRoundRect(
                    brush = brush,
                    topLeft = Offset(padX, trackTop),
                    size = Size(usableW, trackH),
                    cornerRadius = radius,
                )
                drawRoundRect(
                    color = border,
                    topLeft = Offset(padX, trackTop),
                    size = Size(usableW, trackH),
                    cornerRadius = radius,
                    style = Stroke(width = 1.dp.toPx()),
                )
                val cx = padX + clamped * usableW
                val cy = size.height / 2f
                val r = 9.dp.toPx()
                if (classic) {
                    drawCircle(Color.White, radius = r + 1.5.dp.toPx(), center = Offset(cx, cy))
                    drawCircle(thumbColor, radius = r - 1.dp.toPx(), center = Offset(cx, cy))
                    drawCircle(thumbRim.copy(alpha = 0.45f), radius = r + 1.5.dp.toPx(), center = Offset(cx, cy), style = Stroke(1.dp.toPx()))
                } else {
                    val side = r * 1.85f
                    drawRect(Color.White, Offset(cx - side / 2f, cy - side / 2f), Size(side, side))
                    val inner = side - 4.dp.toPx()
                    drawRect(thumbColor, Offset(cx - inner / 2f, cy - inner / 2f), Size(inner, inner))
                    drawRect(thumbRim, Offset(cx - side / 2f, cy - side / 2f), Size(side, side), style = Stroke(1.dp.toPx()))
                }
            }
        }
    }
}

/** Settings › Appearance › Holiday Themes extensible seasonal page (#5564). */
@Composable
internal fun HolidayThemesPage() {
    val settings = LocalSettings.current
    val classic = LocalLook.current.isClassic

    SettingsPage("Holiday Themes", leading = { BarBack(rememberBack(), "Settings") }) {
        HolidayBannerCard(active = settings.activeHoliday, autoEnabled = settings.holidayAuto)

        FormSection(
            "Schedule",
            footer = "Automatically enables seasonal themes on their holiday dates (e.g. Dec 25, Dec 31 20:00 – Jan 2) and restores your palettes afterward. Manual changes are always respected.",
        ) {
            ToggleRow(
                label = "Auto-Enable on Holidays",
                checked = settings.holidayAuto,
                first = true,
            ) { settings.chooseHolidayAuto(it) }
        }

        FormSection("Active Holiday") {
            HolidayTheme.entries.forEachIndexed { idx, entry ->
                val selected = settings.activeHoliday == entry
                FormRow(first = idx == 0, onClick = { settings.chooseHoliday(entry) }) {
                    Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                        Text(
                            entry.displayName,
                            color = Theme.ink,
                            style = if (classic) plain(16, FontWeight.Medium) else mono(14, FontWeight.SemiBold),
                            maxLines = 1,
                        )
                        Text(
                            entry.subtitle,
                            color = Theme.secondaryInk,
                            style = plain(12),
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                    if (classic) {
                        if (selected) Text("✓", color = Theme.signal, style = plain(16, FontWeight.SemiBold))
                    } else {
                        Text(
                            if (selected) "<x>" else "< >",
                            color = if (selected) Theme.signal else Theme.inkDim,
                            style = mono(13, if (selected) FontWeight.SemiBold else FontWeight.Normal),
                        )
                    }
                }
            }
        }

        FormSection(
            "Color Behavior",
            footer = "Keep your chosen Light/Dark color palette and only add seasonal decorations.",
        ) {
            ToggleRow(
                label = "Decorations Only",
                checked = settings.holidayDecorationsOnly,
                first = true,
            ) { settings.chooseHolidayDecorationsOnly(it) }
        }
    }
}

@Composable
private fun HolidayBannerCard(active: HolidayTheme, autoEnabled: Boolean) {
    val classic = LocalLook.current.isClassic
    val dark = Theme.isDark
    val isNewYear = active == HolidayTheme.NewYear
    val bgTop = when {
        isNewYear && dark -> Color(0xFF162242)
        isNewYear -> Color(0xFFD9E4F5)
        dark -> Color(0xFF13241B)
        else -> Color(0xFFDCEAF8)
    }
    val bgBottom = when {
        isNewYear && dark -> Color(0xFF0B0F1A)
        isNewYear -> Color(0xFFF7F9FC)
        dark -> Color(0xFF0E1712)
        else -> Color(0xFFF3F8FD)
    }
    val accent = when {
        isNewYear && dark -> Color(0xFFE8B949)
        isNewYear -> Color(0xFF24468E)
        dark -> Color(0xFFE5484D)
        else -> Color(0xFFC82834)
    }
    val iconAccent = when {
        isNewYear && dark -> Color(0xFFF5C451)
        isNewYear -> Color(0xFFC68A1C)
        else -> accent
    }
    val titleInk = when {
        isNewYear && dark -> Color(0xFFF4EFE6)
        isNewYear -> Color(0xFF151B28)
        dark -> Color(0xFFEEF4EE)
        else -> Color(0xFF17202A)
    }
    val subInk = when {
        isNewYear && dark -> Color(0xFFAEB5C7)
        isNewYear -> Color(0xFF465066)
        dark -> Color(0xFFA0B2A6)
        else -> Color(0xFF485869)
    }
    val border = when {
        isNewYear && dark -> Color(0xFF283450)
        isNewYear -> Color(0xFFD5DFEE)
        dark -> Color(0xFF283D31)
        else -> Color(0xFFC3D5E8)
    }
    val pillTextOnAccent = if (isNewYear && dark) Color(0xFF0B0F1A) else Color.White
    val shape = if (classic) RoundedCornerShape(14.dp) else RectangleShape

    val showMiniBulbs = !Theme.hasHolidayDecor
    Box(
        Modifier
            .fillMaxWidth()
            .padding(top = 6.dp)
            .clip(shape)
            .background(Brush.verticalGradient(listOf(bgTop, bgBottom)))
            .border(1.dp, border, shape),
    ) {
        // Preview miniature fairy lights only when the real NavBar garland isn't already active above.
        if (showMiniBulbs) {
            Canvas(Modifier.fillMaxWidth().height(16.dp)) {
                val bulbs = listOf(Color(0xFFE5484D), Color(0xFFF5B942), Color(0xFF34C77B), Color(0xFF4EA4F6))
                val count = 10
                val step = size.width / count
                for (i in 0 until count) {
                    val cx = (i + 0.5f) * step
                    val c = bulbs[i % bulbs.size]
                    drawCircle(c.copy(alpha = 0.28f), radius = 6.dp.toPx(), center = Offset(cx, 7.dp.toPx()))
                    drawCircle(c, radius = 2.6.dp.toPx(), center = Offset(cx, 7.dp.toPx()))
                }
            }
        }
        Row(
            Modifier.fillMaxWidth().padding(start = 14.dp, end = 14.dp, top = if (showMiniBulbs) 20.dp else 14.dp, bottom = 14.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            // Crisp seasonal icon badge (4-point star for New Year's Day, snowflake for Christmas / default).
            Box(
                Modifier
                    .size(38.dp)
                    .background(iconAccent.copy(alpha = if (dark) 0.22f else 0.14f), if (classic) RoundedCornerShape(10.dp) else RectangleShape)
                    .border(1.dp, iconAccent.copy(alpha = 0.38f), if (classic) RoundedCornerShape(10.dp) else RectangleShape),
                contentAlignment = Alignment.Center,
            ) {
                Canvas(Modifier.size(20.dp)) {
                    val center = Offset(size.width / 2f, size.height / 2f)
                    if (isNewYear) {
                        drawFourPointStar(
                            center = center,
                            radius = size.minDimension * 0.45f,
                            color = iconAccent,
                            classic = classic,
                        )
                    } else {
                        val r = size.minDimension * 0.44f
                        val sw = 1.4.dp.toPx()
                        for (i in 0 until 6) {
                            val a = i * 60.0 * PI / 180.0
                            val dx = cos(a).toFloat()
                            val dy = sin(a).toFloat()
                            drawLine(accent, center, Offset(center.x + dx * r, center.y + dy * r), strokeWidth = sw, cap = StrokeCap.Round)
                            val bx = center.x + dx * r * 0.58f
                            val by = center.y + dy * r * 0.58f
                            val bl = r * 0.34f
                            for (side in listOf(-1f, 1f)) {
                                val ba = a + side * (45.0 * PI / 180.0)
                                drawLine(
                                    accent,
                                    Offset(bx, by),
                                    Offset(bx + cos(ba).toFloat() * bl, by + sin(ba).toFloat() * bl),
                                    strokeWidth = sw * 0.8f,
                                    cap = StrokeCap.Round,
                                )
                            }
                        }
                    }
                }
            }
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Text(
                    "Seasonal Themes",
                    color = titleInk,
                    style = if (classic) plain(16, FontWeight.SemiBold) else mono(14, FontWeight.SemiBold),
                )
                Text(
                    "Christmas, New Year's Day & future holidays adapt here without altering your palettes",
                    color = subInk,
                    style = plain(12).copy(lineHeight = 16.sp),
                )
            }
            val pillLabel = when {
                active != HolidayTheme.None -> active.displayName
                autoEnabled -> "Auto"
                else -> "Off"
            }
            Box(
                Modifier
                    .background(
                        if (active != HolidayTheme.None) accent else titleInk.copy(alpha = 0.10f),
                        if (classic) RoundedCornerShape(999.dp) else RectangleShape,
                    )
                    .padding(horizontal = 9.dp, vertical = 4.dp),
            ) {
                Text(
                    pillLabel,
                    color = if (active != HolidayTheme.None) pillTextOnAccent else titleInk,
                    style = mono(11, FontWeight.SemiBold),
                    maxLines = 1,
                )
            }
        }
    }
}
