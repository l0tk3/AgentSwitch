package com.agentswitch.android.terminals

import android.content.ClipData
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.RectangleShape
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.platform.ClipEntry
import androidx.compose.ui.platform.LocalClipboard
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.agentswitch.android.design.LocalLook
import com.agentswitch.android.design.Theme
import com.agentswitch.android.design.code
import com.agentswitch.android.design.lookShape
import com.agentswitch.android.design.lookWord
import com.agentswitch.android.design.mono
import com.agentswitch.android.design.plain
import com.agentswitch.kit.api.RecordItem
import com.agentswitch.kit.feed.RecordNoteDisplay
import com.agentswitch.kit.feed.RecordNoteKind
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/**
 * Simple View `.note` renderer (Option B — Linear Inline Stream, `#5617`):
 * - Lifecycle notes (`Compacted`, `Interrupted`, screen notices): quiet centered hairline divider.
 * - Agent turn errors (`Error:` / `API Error:`): zero-box left-aligned inline stream notice with
 *   a 2dp left semantic guide rail, collapsible raw details + 1-tap Copy, and contextual Retry
 *   only on the latest unrecovered retryable failure.
 * - Historical recovered errors shrink to a single quiet expandable line.
 */
@Composable
internal fun RecordNoteRow(
    item: RecordItem,
    isHistorical: Boolean = true,
    onRetry: (() -> Unit)? = null,
    retryBusy: Boolean = false,
    demoExpand: Boolean = false,
) {
    val parsed = remember(item.text) { RecordNoteDisplay.classify(item.text) }
    when (parsed) {
        is RecordNoteKind.Lifecycle -> LifecycleNoteRow(parsed)
        is RecordNoteKind.TurnError -> TurnErrorNoticeRow(
            error = parsed,
            at = item.at,
            isHistorical = isHistorical,
            onRetry = onRetry,
            retryBusy = retryBusy,
            demoExpand = demoExpand,
        )
    }
}

@Composable
private fun LifecycleNoteRow(note: RecordNoteKind.Lifecycle) {
    val classic = LocalLook.current.isClassic
    val text = lookWord(note.text)
    if (classic) {
        val ruleColor = Theme.line.copy(alpha = 0.55f)
        Row(
            Modifier.fillMaxWidth().padding(vertical = 2.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            Box(Modifier.weight(1f).height(1.dp).background(ruleColor))
            Text(text, color = Theme.inkDim, style = mono(11), maxLines = 2, overflow = TextOverflow.Ellipsis)
            Box(Modifier.weight(1f).height(1.dp).background(ruleColor))
        }
    } else {
        Row(
            Modifier.fillMaxWidth().padding(vertical = 2.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Box(Modifier.weight(1f).height(1.dp).background(Theme.line))
            Box(
                Modifier
                    .background(Theme.deck, RectangleShape)
                    .border(1.dp, Theme.line, RectangleShape)
                    .padding(horizontal = 7.dp, vertical = 2.dp),
            ) {
                Text(
                    "[ ${text.uppercase()} ]",
                    color = Theme.inkDim,
                    style = mono(10),
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
            Box(Modifier.weight(1f).height(1.dp).background(Theme.line))
        }
    }
}

@Composable
private fun TurnErrorNoticeRow(
    error: RecordNoteKind.TurnError,
    at: Long,
    isHistorical: Boolean,
    onRetry: (() -> Unit)?,
    retryBusy: Boolean,
    demoExpand: Boolean,
) {
    val classic = LocalLook.current.isClassic
    var expanded by remember(error.raw, demoExpand) { mutableStateOf(demoExpand) }
    val toneColor = if (error.tone == RecordNoteKind.TurnError.Tone.Waiting) Theme.waiting else Theme.failed
    val timeText = remember(at) { if (RecordNoteDisplay.hasValidTimestamp(at)) recordRelative(at) else null }
    val showRetry = !isHistorical && error.retryable && onRetry != null

    Column(
        Modifier.fillMaxWidth().padding(vertical = 2.dp),
        verticalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        if (isHistorical) {
            // Ultra-quiet single-line historical error (tap anywhere on row to inspect details).
            Row(
                Modifier
                    .fillMaxWidth()
                    .clickable(remember { MutableInteractionSource() }, null, role = Role.Button) { expanded = !expanded }
                    .padding(vertical = 2.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(7.dp),
            ) {
                if (classic) {
                    Box(Modifier.size(6.dp).background(toneColor.copy(alpha = 0.55f), CircleShape))
                    Text(
                        error.title,
                        color = Theme.secondaryInk,
                        style = plain(13, FontWeight.Medium),
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                    error.code?.let { c ->
                        Text(c, color = Theme.inkDim, style = code(11), maxLines = 1)
                    }
                    timeText?.let { t ->
                        Text("· $t", color = Theme.inkDim, style = mono(11), maxLines = 1)
                    }
                    Spacer(Modifier.weight(1f))
                    Text(
                        if (expanded) "Details ▾" else "Details ▸",
                        color = Theme.inkDim,
                        style = mono(11),
                        maxLines = 1,
                    )
                } else {
                    Text(
                        if (error.tone == RecordNoteKind.TurnError.Tone.Waiting) "[~]" else "[!]",
                        color = toneColor.copy(alpha = 0.65f),
                        style = mono(11, FontWeight.Bold),
                        maxLines = 1,
                    )
                    Text(
                        error.title.uppercase(),
                        color = Theme.inkDim,
                        style = mono(11, FontWeight.Medium),
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                    error.code?.let { c -> Text(c, color = Theme.inkDim, style = mono(10), maxLines = 1) }
                    timeText?.let { t -> Text("· $t", color = Theme.inkDim, style = mono(10), maxLines = 1) }
                    Spacer(Modifier.weight(1f))
                    Text(if (expanded) "v" else ">", color = Theme.inkDim, style = mono(11), maxLines = 1)
                }
            }

            if (expanded) {
                ErrorGuideBody(
                    error = error,
                    toneColor = toneColor.copy(alpha = 0.55f),
                    expanded = true,
                    showToggle = false,
                    onToggle = { expanded = !expanded },
                )
            }
        } else {
            // Active (latest unrecovered) error: crisp header row + indented 2dp guide-rail body.
            Row(
                Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                val meta = error.resetHint ?: timeText
                if (classic) {
                    Row(
                        Modifier.weight(1f),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(7.dp),
                    ) {
                        Box(Modifier.size(7.dp).background(toneColor, CircleShape))
                        Text(
                            error.title,
                            color = Theme.ink,
                            style = plain(14, FontWeight.SemiBold),
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                        error.code?.let { c ->
                            Box(
                                Modifier
                                    .background(toneColor.copy(alpha = 0.12f), RoundedCornerShape(5.dp))
                                    .padding(horizontal = 5.dp, vertical = 1.dp),
                            ) {
                                Text(c, color = toneColor, style = code(10, FontWeight.SemiBold), maxLines = 1)
                            }
                        }
                        if (meta != null) {
                            Text(
                                meta,
                                color = Theme.inkDim,
                                style = mono(11),
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                    }
                    if (showRetry) {
                        val tint = if (error.tone == RecordNoteKind.TurnError.Tone.Waiting) Theme.waiting else Theme.signal
                        Box(
                            Modifier
                                .alpha(if (retryBusy) 0.45f else 1f)
                                .clip(RoundedCornerShape(7.dp))
                                .background(tint.copy(alpha = if (Theme.isDark) 0.18f else 0.12f))
                                .clickable(enabled = !retryBusy, role = Role.Button, onClickLabel = "Retry") { onRetry() }
                                .padding(horizontal = 10.dp, vertical = 4.dp),
                        ) {
                            Text("↻ Retry", color = tint, style = mono(12, FontWeight.SemiBold), maxLines = 1)
                        }
                    }
                } else {
                    Row(
                        Modifier.weight(1f),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(7.dp),
                    ) {
                        Text(
                            if (error.tone == RecordNoteKind.TurnError.Tone.Waiting) "[~]" else "[!]",
                            color = toneColor,
                            style = mono(12, FontWeight.Bold),
                            maxLines = 1,
                        )
                        Text(
                            error.title.uppercase(),
                            color = Theme.ink,
                            style = mono(12, FontWeight.Bold),
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                        error.code?.let { c ->
                            Box(
                                Modifier
                                    .background(toneColor.copy(alpha = 0.14f), RectangleShape)
                                    .border(1.dp, toneColor.copy(alpha = 0.45f), RectangleShape)
                                    .padding(horizontal = 5.dp, vertical = 1.dp),
                            ) {
                                Text(c, color = toneColor, style = mono(10, FontWeight.SemiBold), maxLines = 1)
                            }
                        }
                    }
                    if (showRetry) {
                        val tint = if (error.tone == RecordNoteKind.TurnError.Tone.Waiting) Theme.waiting else Theme.signal
                        Box(
                            Modifier
                                .alpha(if (retryBusy) 0.45f else 1f)
                                .border(1.dp, tint, RectangleShape)
                                .clickable(enabled = !retryBusy, role = Role.Button, onClickLabel = "Retry") { onRetry() }
                                .padding(horizontal = 7.dp, vertical = 2.dp),
                        ) {
                            Text("[ Retry ]", color = tint, style = mono(11, FontWeight.SemiBold), maxLines = 1)
                        }
                    }
                }
            }

            ErrorGuideBody(
                error = error,
                toneColor = if (classic) toneColor.copy(alpha = 0.45f) else toneColor,
                expanded = expanded,
                showToggle = true,
                onToggle = { expanded = !expanded },
            )
        }
    }
}

@Composable
private fun ErrorGuideBody(
    error: RecordNoteKind.TurnError,
    toneColor: Color,
    expanded: Boolean,
    showToggle: Boolean,
    onToggle: () -> Unit,
) {
    val classic = LocalLook.current.isClassic
    val clipboard = LocalClipboard.current
    val scope = rememberCoroutineScope()
    var copied by remember { mutableStateOf(false) }

    LaunchedEffect(copied) {
        if (copied) {
            delay(1500)
            copied = false
        }
    }

    Column(
        Modifier
            .fillMaxWidth()
            .padding(start = if (classic) 2.5.dp else 5.dp)
            .drawBehind {
                drawRect(toneColor, Offset.Zero, Size(2.dp.toPx(), size.height))
            }
            .padding(start = 11.dp),
        verticalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        Text(
            error.summary,
            color = Theme.secondaryInk,
            style = plain(13),
        )
        if (showToggle) {
            Text(
                text = if (classic) {
                    if (expanded) "Details ▾" else "Details ▸"
                } else {
                    if (expanded) "v DETAILS" else "> DETAILS"
                },
                modifier = Modifier
                    .clickable(remember { MutableInteractionSource() }, null, role = Role.Button) { onToggle() }
                    .padding(vertical = 2.dp),
                color = Theme.inkDim,
                style = mono(if (classic) 12 else 11, FontWeight.Medium),
            )
        }
        if (expanded) {
            val shape = lookShape(8.dp)
            val boxGround = if (classic) Theme.code else Theme.deck
            Column(
                Modifier
                    .fillMaxWidth()
                    .background(boxGround, shape)
                    .border(1.dp, Theme.line, shape)
                    .padding(horizontal = 10.dp, vertical = 8.dp),
                verticalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    Text("Raw error", color = Theme.inkDim, style = mono(10))
                    Spacer(Modifier.weight(1f))
                    val copyShape = lookShape(6.dp)
                    Box(
                        Modifier
                            .clip(copyShape)
                            .background(Theme.panel)
                            .border(1.dp, Theme.line, copyShape)
                            .clickable(role = Role.Button, onClickLabel = "Copy error details") {
                                scope.launch {
                                    clipboard.setClipEntry(ClipEntry(ClipData.newPlainText("Error details", error.raw)))
                                    copied = true
                                }
                            }
                            .padding(horizontal = 8.dp, vertical = 2.dp),
                    ) {
                        Text(
                            text = if (classic) {
                                if (copied) "Copied ✓" else "Copy"
                            } else {
                                if (copied) "[ Copied ]" else "[ Copy ]"
                            },
                            color = if (copied) Theme.done else Theme.secondaryInk,
                            style = mono(10, FontWeight.SemiBold),
                            maxLines = 1,
                        )
                    }
                }
                Box(Modifier.fillMaxWidth().heightIn(max = 180.dp).verticalScroll(rememberScrollState())) {
                    SelectionContainer {
                        Text(
                            error.raw,
                            color = Theme.secondaryInk,
                            style = code(11),
                        )
                    }
                }
            }
        }
    }
}

/**
 * Compact, dismissible above-composer dock error banner (`page.error`, `#5617`):
 * soft tinted frame in Classic, crisp 1dp framed strip in Pixel, with instant `×` dismiss.
 */
@Composable
internal fun DockErrorBanner(
    error: String,
    onDismiss: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val classic = LocalLook.current.isClassic
    val dark = Theme.isDark
    val failed = Theme.failed
    val shape = if (classic) RoundedCornerShape(10.dp) else RectangleShape
    val bg = if (classic) failed.copy(alpha = if (dark) 0.14f else 0.08f) else Theme.deck
    val border = if (classic) failed.copy(alpha = 0.30f) else failed
    val textColor = if (classic) (if (dark) Theme.ink else failed) else Theme.ink

    Row(
        modifier
            .fillMaxWidth()
            .background(bg, shape)
            .border(1.dp, border, shape)
            .padding(start = 10.dp, end = 6.dp, top = 7.dp, bottom = 7.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        if (classic) {
            Box(
                Modifier.size(18.dp).background(failed, CircleShape),
                contentAlignment = Alignment.Center,
            ) {
                Text("!", color = Color.White, style = plain(11, FontWeight.Bold), maxLines = 1)
            }
        } else {
            Text("[!]", color = failed, style = mono(11, FontWeight.Bold), maxLines = 1)
        }
        Text(
            error,
            Modifier.weight(1f),
            color = textColor,
            style = plain(12),
            maxLines = 2,
            overflow = TextOverflow.Ellipsis,
        )
        Box(
            Modifier
                .size(28.dp)
                .clip(if (classic) RoundedCornerShape(6.dp) else RectangleShape)
                .clickable(role = Role.Button, onClickLabel = "dismiss", onClick = onDismiss)
                .semantics { contentDescription = "dismiss" },
            contentAlignment = Alignment.Center,
        ) {
            if (classic) {
                val tint = if (dark) Theme.secondaryInk else failed
                Canvas(Modifier.size(11.dp)) {
                    val sw = 1.6.dp.toPx()
                    drawLine(tint, Offset(0f, 0f), Offset(size.width, size.height), strokeWidth = sw, cap = StrokeCap.Round)
                    drawLine(tint, Offset(size.width, 0f), Offset(0f, size.height), strokeWidth = sw, cap = StrokeCap.Round)
                }
            } else {
                Text("[×]", color = failed, style = mono(11, FontWeight.Bold), maxLines = 1)
            }
        }
    }
}
