package com.agentswitch.android.design

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.defaultMinSize
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.LocalContentColor
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchColors
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.RectangleShape
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.toggleableState
import androidx.compose.ui.state.ToggleableState
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import com.agentswitch.kit.design.PixelIcon

/**
 * Crisp flat 1-2 tone Pixel Design System v2 icon view (mirrors iOS `PixelIconView` and Mac `PixelIconView`).
 * Snaps every pixel cell to an exact integer number of physical screen pixels so edges never blur.
 * - `#` draws at 100% of [color]
 * - `:` draws at 42% of [color]
 */
@Composable
fun PixelIconView(
    icon: PixelIcon,
    modifier: Modifier = Modifier,
    tier: PixelIcon.Tier = PixelIcon.Tier.Inline,
    cellDp: Double? = null,
    color: Color = LocalContentColor.current,
) {
    val density = LocalDensity.current.density
    val px = PixelIcon.cellPx(density, cellDp ?: tier.targetDp)
    val widthDp = (icon.width * px / density).dp
    val heightDp = (icon.height * px / density).dp
    val secondary = color.copy(alpha = color.alpha * 0.42f)
    Canvas(modifier.size(widthDp, heightDp).clearAndSetSemantics { }) {
        for (c in icon.cells) {
            drawRect(
                color = if (c.primary) color else secondary,
                topLeft = Offset(c.x * px, c.y * px),
                size = Size(px, px),
            )
        }
    }
}

/**
 * Look-aware toggle switch: native Material 3 [Switch] in Classic mode; sharp 36x20dp square toggle
 * matching Mac & iOS Pixel Design System v2 in Pixel mode.
 * Set [decorative] when the enclosing row owns the single `toggleable(role = Role.Switch)` semantics node.
 */
@Composable
fun LookSwitch(
    checked: Boolean,
    onCheckedChange: ((Boolean) -> Unit)?,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    decorative: Boolean = false,
    colors: SwitchColors = SwitchDefaults.colors(),
) {
    if (LocalLook.current.isClassic) {
        if (decorative) {
            Box(modifier.defaultMinSize(minHeight = 48.dp), contentAlignment = Alignment.Center) {
                Switch(
                    checked = checked,
                    onCheckedChange = null,
                    modifier = Modifier.clearAndSetSemantics { },
                    enabled = enabled,
                    colors = colors,
                )
            }
        } else {
            Switch(checked = checked, onCheckedChange = onCheckedChange, modifier = modifier, enabled = enabled, colors = colors)
        }
        return
    }
    val trackBg = if (checked) Theme.signal.copy(alpha = 0.22f) else Theme.panel
    val trackBorder = if (checked) Theme.signal else Theme.line
    val thumbColor = if (checked) Theme.signal else Theme.secondaryInk
    Box(
        modifier = modifier
            .alpha(if (enabled) 1f else 0.45f)
            .size(width = 36.dp, height = 20.dp)
            .background(trackBg, RectangleShape)
            .border(1.dp, trackBorder, RectangleShape)
            .then(
                when {
                    decorative -> Modifier.clearAndSetSemantics { }
                    onCheckedChange != null -> Modifier.toggleable(
                        value = checked,
                        interactionSource = remember { MutableInteractionSource() },
                        indication = null,
                        enabled = enabled,
                        role = Role.Switch,
                        onValueChange = onCheckedChange,
                    )
                    else -> Modifier.semantics { toggleableState = ToggleableState(checked) }
                },
            )
            .padding(3.dp),
        contentAlignment = if (checked) Alignment.CenterEnd else Alignment.CenterStart,
    ) {
        Box(Modifier.size(12.dp).background(thumbColor, RectangleShape))
    }
}

/**
 * Sharp equal-width zero-jump segmented switch for Pixel mode (mirrors Mac & iOS `PixelSegmentedSwitch`).
 * Uses equal-width segments whenever every label fits cleanly; automatically falls back to natural-width
 * horizontal scrolling under large system font scales (e.g. 200%) so counts and labels are never clipped.
 */
@Composable
fun PixelSegmentedSwitch(
    labels: List<String>,
    selected: Int,
    onSelect: (Int) -> Unit,
    modifier: Modifier = Modifier,
) {
    if (labels.isEmpty()) return
    val boldStyle = mono(13, FontWeight.SemiBold)
    val normalStyle = mono(13, FontWeight.Normal)
    val measurer = rememberTextMeasurer()
    val density = LocalDensity.current
    BoxWithConstraints(modifier.fillMaxWidth()) {
        val equalPadPx = with(density) { (if (labels.size >= 4) 10.dp else 12.dp).toPx() }
        val proportionalPadPx = with(density) { (if (labels.size >= 4) 14.dp else 20.dp).toPx() }
        val dividerPx = with(density) { 1.dp.toPx() }
        val availablePx = with(density) { maxWidth.toPx() }
        val labelWidthsPx = labels.map { label ->
            measurer.measure(label, style = boldStyle, maxLines = 1, softWrap = false).size.width.toFloat()
        }
        val dividersTotalPx = dividerPx * (labels.size - 1)
        val equalSlotPx = (availablePx - dividersTotalPx) / labels.size
        val fitsEqual = (labelWidthsPx.max() + equalPadPx) <= equalSlotPx
        val naturalWidthsPx = labelWidthsPx.map { it + proportionalPadPx }
        val fitsProportional = !fitsEqual && (naturalWidthsPx.sum() + dividersTotalPx) <= availablePx

        if (fitsEqual || fitsProportional) {
            Row(
                Modifier
                    .fillMaxWidth()
                    .height(IntrinsicSize.Min)
                    .defaultMinSize(minHeight = 34.dp)
                    .background(Theme.base, RectangleShape)
                    .border(1.dp, Theme.line, RectangleShape),
            ) {
                for ((i, label) in labels.withIndex()) {
                    if (i > 0) Box(Modifier.width(1.dp).fillMaxHeight().background(Theme.line))
                    val active = i == selected
                    val segWeight = if (fitsEqual) 1f else naturalWidthsPx[i].coerceAtLeast(1f)
                    Box(
                        Modifier
                            .weight(segWeight)
                            .fillMaxHeight()
                            .background(if (active) Theme.fill else Color.Transparent, RectangleShape)
                            .selectable(selected = active, role = Role.RadioButton) { onSelect(i) }
                            .padding(horizontal = 6.dp, vertical = 6.dp),
                        contentAlignment = Alignment.Center,
                    ) {
                        Text(
                            text = label,
                            color = if (active) Theme.onFill else Theme.secondaryInk,
                            style = if (active) boldStyle else normalStyle,
                            maxLines = 1,
                            softWrap = false,
                        )
                    }
                }
            }
        } else {
            Box(
                Modifier
                    .fillMaxWidth()
                    .background(Theme.base, RectangleShape)
                    .border(1.dp, Theme.line, RectangleShape),
            ) {
                Row(
                    Modifier
                        .fillMaxWidth()
                        .horizontalScroll(rememberScrollState())
                        .height(IntrinsicSize.Min)
                        .defaultMinSize(minHeight = 34.dp),
                ) {
                    for ((i, label) in labels.withIndex()) {
                        if (i > 0) Box(Modifier.width(1.dp).fillMaxHeight().background(Theme.line))
                        val active = i == selected
                        Box(
                            Modifier
                                .fillMaxHeight()
                                .background(if (active) Theme.fill else Color.Transparent, RectangleShape)
                                .selectable(selected = active, role = Role.RadioButton) { onSelect(i) }
                                .padding(horizontal = 10.dp, vertical = 6.dp),
                            contentAlignment = Alignment.Center,
                        ) {
                            Text(
                                text = label,
                                color = if (active) Theme.onFill else Theme.secondaryInk,
                                style = if (active) boldStyle else normalStyle,
                                maxLines = 1,
                                softWrap = false,
                            )
                        }
                    }
                }
            }
        }
    }
}

/**
 * Sharp square `−` / `+` stepper buttons for Pixel mode (mirrors Mac & iOS `PixelStepperControl`).
 */
@Composable
fun PixelStepper(
    onMinus: () -> Unit,
    onPlus: () -> Unit,
    canMinus: Boolean,
    canPlus: Boolean,
    modifier: Modifier = Modifier,
) {
    Row(modifier, horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
        Box(
            Modifier
                .size(width = 34.dp, height = 30.dp)
                .background(Theme.base, RectangleShape)
                .border(1.dp, if (canMinus) Theme.line else Theme.line.copy(alpha = 0.5f), RectangleShape)
                .semantics { contentDescription = "Smaller" }
                .clickable(enabled = canMinus, role = Role.Button, onClickLabel = "Smaller", onClick = onMinus),
            contentAlignment = Alignment.Center,
        ) {
            Text("−", color = if (canMinus) Theme.ink else Theme.inkDim, style = mono(16, FontWeight.Medium))
        }
        Box(
            Modifier
                .size(width = 34.dp, height = 30.dp)
                .background(Theme.base, RectangleShape)
                .border(1.dp, if (canPlus) Theme.line else Theme.line.copy(alpha = 0.5f), RectangleShape)
                .semantics { contentDescription = "Larger" }
                .clickable(enabled = canPlus, role = Role.Button, onClickLabel = "Larger", onClick = onPlus),
            contentAlignment = Alignment.Center,
        ) {
            Text("+", color = if (canPlus) Theme.ink else Theme.inkDim, style = mono(16, FontWeight.Medium))
        }
    }
}

/** Flat status dot: sharp 0dp square in Pixel mode, circle in Classic mode. */
@Composable
fun PixelDot(color: Color, modifier: Modifier = Modifier, side: Dp = 6.dp) {
    Box(
        modifier
            .size(side)
            .background(color, if (LocalLook.current.isClassic) CircleShape else RectangleShape)
            .clearAndSetSemantics { },
    )
}
