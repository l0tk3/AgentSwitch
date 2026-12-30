package com.agentswitch.android.design

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.defaultMinSize
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.statusBars
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.IntrinsicMeasurable
import androidx.compose.ui.layout.IntrinsicMeasureScope
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.layout.Measurable
import androidx.compose.ui.layout.MeasureResult
import androidx.compose.ui.layout.MeasureScope
import androidx.compose.ui.node.LayoutModifierNode
import androidx.compose.ui.node.ModifierNodeElement
import androidx.compose.ui.node.invalidateMeasurement
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.constrainHeight
import androidx.compose.ui.unit.dp
import com.agentswitch.kit.design.BarMiddle
import com.agentswitch.kit.design.PixelIcon
import kotlin.math.roundToInt

// The pages a standard app would build from the system's own lists (the iPhone's `Form`, `NavigationStack`): a bar
// with a title, grouped rows. docs/ui-v0.md §7.4: the system's forms keep their round groups in the pixel look too —
// only their labels (`// Label`) and their values (monospaced) are the look's.

/**
 * The bar at the top of a page: the title in the middle, what leads back at the left, the page's actions at the right.
 * It keeps clear of the status bar; a hair rule under it.
 */
@Composable
fun NavBar(
    title: String,
    modifier: Modifier = Modifier,
    subtitle: (@Composable () -> Unit)? = null,
    /** Drawn before the title (the Dispatch tab's mark). */
    mark: (@Composable () -> Unit)? = null,
    /** Replaces the title's text (the Mac switcher); `title` stays its words for the bar's semantics. */
    titleContent: (@Composable () -> Unit)? = null,
    ground: Color = Theme.base,
    leading: @Composable RowScope.() -> Unit = {},
    trailing: @Composable RowScope.() -> Unit = {},
    /** Where the title and its subtitle do not fit between the two sides: a line of their own under them (`BarFrame`). */
    titleBelowWhenNarrow: Boolean = false,
    /** `leading` narrower (back's arrow alone), where the title and its subtitle need the room (`BarFrame`). */
    narrowLeading: (@Composable RowScope.() -> Unit)? = null,
    /** `trailing` narrower (its words in a `…` menu), where the title needs the room even then (`BarFrame`). */
    narrowTrailing: (@Composable RowScope.() -> Unit)? = null,
    /** Shows the compact holiday pill in the leading slot when a holiday theme is active and no custom leading is set. */
    holidayBadge: Boolean = false,
) {
    val holidayDecor = Theme.hasHolidayDecor
    val showBadge = holidayDecor && holidayBadge
    val effectiveLeading: @Composable RowScope.() -> Unit = if (showBadge) {
        { ChristmasHeaderBadge(Modifier.padding(start = 4.dp)) }
    } else leading
    val effectiveNarrowLeading: (@Composable RowScope.() -> Unit)? = if (showBadge) {
        {}
    } else narrowLeading
    Column(modifier.fillMaxWidth().background(ground)) {
        Box(Modifier.fillMaxWidth()) {
            if (holidayDecor) ChristmasBarBackdrop(Modifier.matchParentSize())
            Box(Modifier.fillMaxWidth().windowInsetsPadding(WindowInsets.statusBars)) {
                BarFrame(
                    minHeight = 48.dp,
                    titleBelowWhenNarrow = titleBelowWhenNarrow,
                    leading = { Row(Modifier.padding(start = 8.dp), verticalAlignment = Alignment.CenterVertically, content = effectiveLeading) },
                    middle = {
                        Column(horizontalAlignment = Alignment.CenterHorizontally) {
                            Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                                mark?.invoke()
                                val titleStyle = if (LocalLook.current.isClassic) plain(17, FontWeight.SemiBold) else mono(16, FontWeight.SemiBold)
                                // Its least width is the title whole: back gives up its word before the title is cut (lead #3417).
                                if (titleContent != null) titleContent() else Text(title, Modifier.asksWholeWidth(), color = Theme.ink, style = titleStyle, maxLines = 1, overflow = TextOverflow.Ellipsis)
                            }
                            subtitle?.invoke()
                        }
                    },
                    trailing = { Row(Modifier.padding(end = 8.dp), verticalAlignment = Alignment.CenterVertically, content = trailing) },
                    narrowLeading = effectiveNarrowLeading?.let { { Row(Modifier.padding(start = 8.dp), verticalAlignment = Alignment.CenterVertically, content = it) } },
                    narrowTrailing = narrowTrailing?.let { { Row(Modifier.padding(end = 8.dp), verticalAlignment = Alignment.CenterVertically, content = it) } },
                )
            }
        }
        if (holidayDecor) ChristmasFairyLightsBar() else HairRule()
    }
}

/**
 * A bar's three parts. `middle` (the title and what is under it) gets the width the two sides leave and is centred
 * where that keeps it clear of both, else moved toward the narrower side (Kit's `BarMiddle`, lead #3395); it says less
 * or ends in `…` there. The bar is `minHeight`, or as tall as `middle` or a side is at a larger text size (lead #3334;
 * lead #3422: the topic page's words were cut in half at 200%, held to a bar as tall as its title). A side's width and
 * height are asked before it is measured, so a side cannot hold a `BoxWithConstraints` (it has no intrinsic size);
 * `middle` can (the room's faces).
 *
 * `narrowLeading` (back's arrow alone; lead #3400), then `narrowTrailing` too (the topic page's words in a `…` menu; lead
 * #3422): used instead of `leading` and `trailing` where `middle` is narrower than the least it says it needs (its
 * `minIntrinsicWidth`: the title whole, and the room's line its narrowest way; lead #3417: a long room name keeps its
 * words before back keeps `Rooms`). The ones not used are composed but never placed, so neither drawn nor read.
 * `middle` is then asked too.
 *
 * `titleBelowWhenNarrow` (the Files page, Add to Reply; lead #3400): where `middle` as wide as it wants would not stay
 * centred clear of both sides, the sides keep their row and `middle` takes a line of its own under them, centred, 16dp
 * from each edge at most. Its width is then asked too, so it cannot hold a `BoxWithConstraints` either.
 */
@Composable
fun BarFrame(
    minHeight: Dp,
    leading: @Composable () -> Unit,
    middle: @Composable () -> Unit,
    trailing: @Composable () -> Unit = {},
    titleBelowWhenNarrow: Boolean = false,
    narrowLeading: (@Composable () -> Unit)? = null,
    narrowTrailing: (@Composable () -> Unit)? = null,
) {
    Layout(contents = listOf(leading, middle, trailing, narrowLeading ?: {}, narrowTrailing ?: {}), modifier = Modifier.fillMaxWidth()) { (wide, title, wideEnd, narrow, narrowEnd), constraints ->
        val width = constraints.maxWidth
        fun across(side: List<Measurable>) = side.sumOf { it.maxIntrinsicWidth(Constraints.Infinity) }
        // From the widest to the narrowest: back gives up its word first, then the words at the end go into `…`.
        val ways = listOfNotNull(
            wide to wideEnd,
            if (narrowLeading != null) narrow to wideEnd else null,
            if (narrowTrailing != null) (if (narrowLeading != null) narrow else wide) to narrowEnd else null,
        )
        val sizes = ways.map { (s, e) -> across(s) to across(e) }
        val least = if (ways.size == 1) 0 else title.maxOfOrNull { it.minIntrinsicWidth(Constraints.Infinity) } ?: 0
        val way = BarMiddle.way(width, least, sizes)
        val (start, end) = ways[way]
        val (startWidth, endWidth) = sizes[way]
        // Halves round as the `Box` this replaces placed them (`Alignment.Center`), so a bar that fits moves no pixel.
        fun half(space: Int) = (space / 2f).roundToInt()
        val below = titleBelowWhenNarrow && BarMiddle.below(width, startWidth, endWidth, title.maxOfOrNull { it.maxIntrinsicWidth(Constraints.Infinity) } ?: 0)
        if (below) {
            val margin = Theme.Space.l.roundToPx()
            val starts = start.map { it.measure(Constraints(maxWidth = width)) }
            val ends = end.map { it.measure(Constraints(maxWidth = width)) }
            val row = maxOf(minHeight.roundToPx(), (starts + ends).maxOfOrNull { it.height } ?: 0)
            val titles = title.map { it.measure(Constraints(maxWidth = (width - 2 * margin).coerceAtLeast(0))) }
            val under = titles.maxOfOrNull { it.height } ?: 0
            val height = constraints.constrainHeight(row + under + Theme.Space.s.roundToPx())
            layout(width, height) {
                starts.forEach { it.placeRelative(0, half(row - it.height)) }
                ends.forEach { it.placeRelative(width - it.width, half(row - it.height)) }
                titles.forEach { it.placeRelative(half(width - it.width), row) }
            }
        } else {
            val titles = title.map { it.measure(Constraints(maxWidth = BarMiddle.room(width, startWidth, endWidth))) }
            val tallest = (start + end).maxOfOrNull { it.maxIntrinsicHeight(Constraints.Infinity) } ?: 0
            val height = constraints.constrainHeight(maxOf(minHeight.roundToPx(), titles.maxOfOrNull { it.height } ?: 0, tallest))
            val sides = Constraints(maxWidth = width, maxHeight = height)
            val starts = start.map { it.measure(sides) }
            val ends = end.map { it.measure(sides) }
            layout(width, height) {
                starts.forEach { it.placeRelative(0, half(height - it.height)) }
                ends.forEach { it.placeRelative(width - it.width, half(height - it.height)) }
                titles.forEach { it.placeRelative(BarMiddle.x(width, startWidth, endWidth, it.width), half(height - it.height)) }
            }
        }
    }
}

/**
 * Asks for all of its width as its least (`minIntrinsicWidth`), for a bar deciding what to give up: a title or a state
 * line shown whole if it can be, so back's word goes before it is cut (lead #3417). Measured and placed as it is.
 */
fun Modifier.asksWholeWidth(): Modifier = this then AsksWholeWidth

private data object AsksWholeWidth : ModifierNodeElement<AsksWholeWidthNode>() {
    override fun create() = AsksWholeWidthNode()
    override fun update(node: AsksWholeWidthNode) {}
}

private class AsksWholeWidthNode : Modifier.Node(), LayoutModifierNode {
    override fun MeasureScope.measure(measurable: Measurable, constraints: Constraints): MeasureResult {
        val placeable = measurable.measure(constraints)
        return layout(placeable.width, placeable.height) { placeable.place(0, 0) }
    }

    override fun IntrinsicMeasureScope.minIntrinsicWidth(measurable: IntrinsicMeasurable, height: Int) = measurable.maxIntrinsicWidth(height)
}

/** Asks a parent for `height` as its least and most height; measured and placed as it is. */
private data class AsksHeight(val height: Int) : ModifierNodeElement<AsksHeightNode>() {
    override fun create() = AsksHeightNode(height)
    override fun update(node: AsksHeightNode) {
        if (node.height != height) { node.height = height; node.invalidateMeasurement() }
    }
}

private class AsksHeightNode(var height: Int) : Modifier.Node(), LayoutModifierNode {
    override fun MeasureScope.measure(measurable: Measurable, constraints: Constraints): MeasureResult {
        val placeable = measurable.measure(constraints)
        return layout(placeable.width, placeable.height) { placeable.place(0, 0) }
    }

    override fun IntrinsicMeasureScope.minIntrinsicHeight(measurable: IntrinsicMeasurable, width: Int) = height
    override fun IntrinsicMeasureScope.maxIntrinsicHeight(measurable: IntrinsicMeasurable, width: Int) = height
}

/** A word in a bar that acts (`Cancel`, `Done`, `New`): the look's short-word font, the ink; dim when it cannot act. */
@Composable
fun BarWord(word: String, onClick: () -> Unit, modifier: Modifier = Modifier, enabled: Boolean = true, color: Color = Theme.ink) {
    Text(
        word,
        modifier.clip(lookShape(6.dp)).clickable(enabled, role = Role.Button, onClick = onClick).padding(horizontal = 10.dp, vertical = 10.dp),
        color = if (enabled) color else Theme.inkDim,
        style = mono(16),
        maxLines = 1,
    )
}

/**
 * `‹ Back`: what leads back from a page. `showWord` false: the arrow alone where the bar is too narrow for the word
 * (the terminal page's and the room's, lead #3400), still read as the word.
 *
 * The classic `‹` asks a bar only for its height down to its baseline (lead #3422): the arrow sits above it, and its
 * line goes on well below (at 100% a little taller than 48dp, at 130% 6dp more). Held to the bar as it always was, it
 * makes no bar taller until the arrow itself would be cut (200%).
 */
@Composable
fun BarBack(onClick: () -> Unit, word: String = "Back", showWord: Boolean = true) {
    val classic = LocalLook.current.isClassic
    val spoken = word.ifEmpty { "Back" }
    val arrowOnly = !showWord && word.isNotEmpty()
    Row(
        Modifier
            .clip(lookShape(6.dp))
            .then(if (arrowOnly || (word.isEmpty() && !classic)) Modifier.semantics { contentDescription = spoken } else Modifier)
            .clickable(role = Role.Button, onClickLabel = spoken, onClick = onClick)
            .padding(horizontal = 8.dp, vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        if (classic) {
            val arrow = plain(24)
            val measurer = rememberTextMeasurer()
            val baseline = remember(measurer, arrow) { measurer.measure("‹", arrow).firstBaseline.roundToInt() }
            Text("‹", color = Theme.ink, style = arrow, modifier = Modifier.padding(end = 4.dp, bottom = 3.dp).then(AsksHeight(baseline)).then(if (arrowOnly) Modifier.clearAndSetSemantics { } else Modifier))
            if (!arrowOnly) Text(word, color = Theme.ink, style = plain(17), maxLines = 1)
        } else {
            PixelIconView(PixelIcon.back, Modifier.padding(end = if (arrowOnly) 0.dp else 6.dp), tier = PixelIcon.Tier.Inline, color = Theme.ink)
            if (!arrowOnly) Text(word, color = Theme.ink, style = mono(15), maxLines = 1)
        }
    }
}

/** A page of grouped rows under a bar, scrolling, clear of the system's bars and the keyboard. */
@OptIn(androidx.compose.foundation.ExperimentalFoundationApi::class)
@Composable
fun FormPage(
    title: String,
    modifier: Modifier = Modifier,
    leading: @Composable RowScope.() -> Unit = {},
    trailing: @Composable RowScope.() -> Unit = {},
    content: @Composable ColumnScope.() -> Unit,
) {
    val spec = rememberRowInSight()
    Column(modifier.fillMaxSize().background(Theme.base)) {
        NavBar(title, leading = leading, trailing = trailing)
        androidx.compose.runtime.CompositionLocalProvider(androidx.compose.foundation.gestures.LocalBringIntoViewSpec provides spec) { Column(
            // The keyboard takes from what scrolls, not from what is in it: a field under it comes up over it, the words
            // beside it (`Save`) with it (lead #4789).
            Modifier.fillMaxSize().imePadding().verticalScroll(rememberScrollState())
                .windowInsetsPadding(WindowInsets.safeDrawing.excludeTop())
                .padding(horizontal = 16.dp, vertical = 8.dp),
            content = content,
        ) }
    }
}

/** A field brought over the keyboard comes with the rest of its row under it, not by its line of text alone. */
@OptIn(androidx.compose.foundation.ExperimentalFoundationApi::class)
@Composable
private fun rememberRowInSight(): androidx.compose.foundation.gestures.BringIntoViewSpec {
    val under = with(androidx.compose.ui.platform.LocalDensity.current) { 20.dp.toPx() }
    return androidx.compose.runtime.remember(under) {
        object : androidx.compose.foundation.gestures.BringIntoViewSpec {
            override fun calculateScrollDistance(offset: Float, size: Float, containerSize: Float): Float =
                super.calculateScrollDistance(offset, if (size + under <= containerSize) size + under else size, containerSize)
        }
    }
}

/** The safe area without its top (a bar above has taken that). */
@Composable
private fun WindowInsets.excludeTop(): WindowInsets = object : WindowInsets {
    override fun getTop(density: androidx.compose.ui.unit.Density) = 0
    override fun getBottom(density: androidx.compose.ui.unit.Density) = this@excludeTop.getBottom(density)
    override fun getLeft(density: androidx.compose.ui.unit.Density, layoutDirection: androidx.compose.ui.unit.LayoutDirection) = this@excludeTop.getLeft(density, layoutDirection)
    override fun getRight(density: androidx.compose.ui.unit.Density, layoutDirection: androidx.compose.ui.unit.LayoutDirection) = this@excludeTop.getRight(density, layoutDirection)
}

/** A group of rows: its label above (`// Label`), a sentence under it when it needs saying. */
@Composable
fun FormSection(label: String? = null, footer: String? = null, modifier: Modifier = Modifier, action: (@Composable () -> Unit)? = null, content: @Composable ColumnScope.() -> Unit) {
    Column(modifier.fillMaxWidth().padding(top = 14.dp)) {
        // A word for the whole group (`Clear All`) stands at the right of its label.
        if (label != null && action != null) Row(Modifier.fillMaxWidth().padding(start = 16.dp), verticalAlignment = Alignment.CenterVertically) {
            SectionLabel(label, Modifier.weight(1f))
            action()
        } else if (label != null) SectionLabel(label, Modifier.padding(start = 16.dp, bottom = 7.dp))
        // The classic look: a grouped list's round card. The pixel look: square rows on a deck a step off the page,
        // with a frame and a hard shadow (docs/ui-v0.md §9.2, user #644).
        Column(
            if (LocalLook.current.isClassic) Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp)).background(Theme.panel)
            else Modifier.fillMaxWidth().deck(),
            content = content,
        )
        if (footer != null) Text(footer, Modifier.padding(start = 16.dp, end = 16.dp, top = 7.dp), color = Theme.secondaryInk, style = plain(13))
    }
}

/** One row of a group: any content, at the row's height and margins; a hair rule above every row but the first. */
@OptIn(androidx.compose.foundation.ExperimentalFoundationApi::class)
@Composable
fun FormRow(modifier: Modifier = Modifier, first: Boolean = false, onClick: (() -> Unit)? = null, onLongClick: (() -> Unit)? = null, content: @Composable RowScope.() -> Unit) {
    Column(Modifier.fillMaxWidth()) {
        if (!first) HairRule(Modifier.padding(start = 16.dp))
        Row(
            modifier.fillMaxWidth()
                .then(
                    // A long press (a task's menu) beside the tap; a row without one is tapped as before.
                    if (onLongClick != null) Modifier.combinedClickable(onLongClick = onLongClick, onClick = onClick ?: {})
                    else if (onClick != null) Modifier.clickable(onClick = onClick) else Modifier,
                )
                .defaultMinSize(minHeight = 46.dp).padding(horizontal = 16.dp, vertical = 10.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(12.dp),
            content = content,
        )
    }
}

/** A row that says one thing about the page's subject: its name at the left, the value at the right. */
@Composable
fun LabeledRow(label: String, value: String, first: Boolean = false, monoValue: Boolean = false) {
    FormRow(first = first) {
        Text(label, color = Theme.ink, style = plain(16), maxLines = 1)
        Spacer(Modifier.width(4.dp))
        Text(
            value, Modifier.weight(1f), color = Theme.secondaryInk, style = if (monoValue) mono(13) else plain(16),
            textAlign = TextAlign.End, maxLines = 2, overflow = TextOverflow.Ellipsis,
        )
    }
}

/** Shared empty state across mobile tabs (Rooms, Browser): quiet mark, title and optional detail (aligned with iOS). */
@Composable
fun EmptyStateView(
    glyph: String,
    title: String,
    message: String? = null,
    modifier: Modifier = Modifier,
    icon: (@Composable () -> Unit)? = null,
) {
    Column(
        modifier.fillMaxWidth().padding(horizontal = Theme.Space.xl, vertical = 44.dp),
        verticalArrangement = Arrangement.spacedBy(Theme.Space.s),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        if (icon != null) {
            Box(Modifier.padding(bottom = 2.dp)) { icon() }
        } else {
            Text(glyph, Modifier.padding(bottom = 2.dp), color = Theme.inkDim, style = mono(22))
        }
        Text(title, color = Theme.ink, style = mono(15, FontWeight.SemiBold), textAlign = TextAlign.Center)
        if (!message.isNullOrEmpty()) {
            Text(
                message,
                Modifier.widthIn(max = 280.dp),
                color = Theme.secondaryInk,
                style = plain(13),
                textAlign = TextAlign.Center,
            )
        }
    }
}
