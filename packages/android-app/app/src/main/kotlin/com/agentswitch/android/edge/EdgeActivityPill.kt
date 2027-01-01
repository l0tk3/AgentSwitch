package com.agentswitch.android.edge

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.snap
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectVerticalDragGestures
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.RectangleShape
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.agentswitch.android.design.DitherShadow
import com.agentswitch.android.design.LocalLook
import com.agentswitch.android.design.Theme
import com.agentswitch.android.design.code
import com.agentswitch.android.design.floatingShadow
import com.agentswitch.android.design.mono
import com.agentswitch.android.design.plain
import com.agentswitch.android.design.reduceMotion
import com.agentswitch.kit.edge.EdgeActivityPillController
import com.agentswitch.kit.edge.EdgeActivityPillState
import com.agentswitch.kit.edge.EdgePillPhase
import kotlinx.coroutines.delay

/** Pure, unit-testable desensitized pill text copy (`#8338`, `#8342`). */
internal data class EdgePillCopy(
    val lead: String,
    val capability: String,
    val badge: String?,
    val trailing: String,
)

@Suppress("UNUSED_PARAMETER")
internal fun edgeActivityPillCopy(
    state: EdgeActivityPillState,
    nowMs: Long,
    classic: Boolean = true,
): EdgePillCopy {
    val badge = if (state.batchCount > 1) "×${state.batchCount}" else null
    return when (state.phase) {
        EdgePillPhase.RUNNING -> {
            val elapsedMs = (nowMs - state.startedAtMs).coerceAtLeast(0L)
            EdgePillCopy(
                lead = state.nodeName,
                capability = state.capabilityShort,
                badge = badge,
                trailing = EdgeActivityPillController.formatDuration(elapsedMs),
            )
        }
        EdgePillPhase.DONE -> {
            val durText = state.durationMs?.let { EdgeActivityPillController.formatDuration(it) }.orEmpty()
            EdgePillCopy(
                lead = "已完成",
                capability = state.capabilityShort,
                badge = badge,
                trailing = durText,
            )
        }
        EdgePillPhase.BLOCKED -> {
            val durText = state.durationMs?.let { EdgeActivityPillController.formatDuration(it) }.orEmpty()
            if (state.isFailure) {
                EdgePillCopy(
                    lead = "调用失败",
                    capability = state.capabilityShort,
                    badge = badge,
                    trailing = state.blockTag?.takeIf { it != "失败" } ?: durText,
                )
            } else {
                EdgePillCopy(
                    lead = "已拦截",
                    capability = state.capabilityShort,
                    badge = badge,
                    trailing = state.blockTag ?: "策略",
                )
            }
        }
    }
}

/**
 * Plan A floating Edge activity pill (`#8338`, `#8342`, Classic + Pixel dual-theme):
 * - Pure floating overlay — zero layout shift on underlying tabs or navigation bars.
 * - Classic: rounded capsule + subtle ambient shimmer line while running + green/red completion hold.
 * - Pixel: sharp `1dp` square box + hard `DitherShadow` + pulsing square indicator + inverted `×n` badge.
 * - Strictly desensitized: shows ONLY node name, short capability label, coalesced count, duration, and safe tag.
 */
@Composable
fun EdgeActivityPill(
    state: EdgeActivityPillState?,
    onClick: () -> Unit,
    onDismiss: () -> Unit = onClick,
    modifier: Modifier = Modifier,
) {
    val still = reduceMotion()
    val dismissThresholdPx = with(LocalDensity.current) { 24.dp.toPx() }
    var lastShown by remember { mutableStateOf(state) }
    if (state != null) lastShown = state
    AnimatedVisibility(
        visible = state != null,
        enter = fadeIn(if (still) snap() else tween(160)),
        exit = fadeOut(if (still) snap() else tween(220)),
        modifier = modifier,
    ) {
        val current = state ?: lastShown ?: return@AnimatedVisibility
        val classic = LocalLook.current.isClassic
        var nowMs by remember(current.startedAtMs, current.phase) {
            mutableLongStateOf(maxOf(current.startedAtMs, System.currentTimeMillis()))
        }
        LaunchedEffect(state != null, current.startedAtMs, current.phase) {
            if (state == null || current.phase != EdgePillPhase.RUNNING) return@LaunchedEffect
            val initialElapsedMs = (System.currentTimeMillis() - current.startedAtMs).coerceAtLeast(0L)
            val monoStartNs = System.nanoTime()
            while (true) {
                val monoElapsedMs = ((System.nanoTime() - monoStartNs) / 1_000_000L).coerceAtLeast(0L)
                nowMs = current.startedAtMs + initialElapsedMs + monoElapsedMs
                delay(100L)
            }
        }
        val copy = edgeActivityPillCopy(current, nowMs = nowMs)

        val accentColor = when (current.phase) {
            EdgePillPhase.RUNNING -> Theme.busy
            EdgePillPhase.DONE -> Theme.done
            EdgePillPhase.BLOCKED -> Theme.failed
        }
        val shape = if (classic) RoundedCornerShape(999.dp) else RectangleShape

        Box(
            Modifier
                .padding(horizontal = 16.dp)
                .widthIn(max = 360.dp)
                .pointerInput(current.startedAtMs) {
                    var totalUp = 0f
                    detectVerticalDragGestures(
                        onDragStart = { totalUp = 0f },
                        onVerticalDrag = { _, dragAmount ->
                            if (dragAmount < 0f) {
                                totalUp += -dragAmount
                                if (totalUp >= dismissThresholdPx) {
                                    totalUp = Float.NEGATIVE_INFINITY
                                    onDismiss()
                                }
                            }
                        },
                    )
                }
                .semantics { liveRegion = LiveRegionMode.Polite },
        ) {
            if (!classic) DitherShadow(Modifier.matchParentSize().offset(3.dp, 3.dp))
            Column(
                (if (classic) {
                    Modifier
                        .floatingShadow(shape)
                        .clip(shape)
                        .background(Theme.panel.copy(alpha = 0.96f), shape)
                        .border(1.dp, accentColor.copy(alpha = 0.42f), shape)
                } else {
                    Modifier
                        .background(Theme.base)
                        .border(1.dp, Theme.ink)
                }).clickable(
                    interactionSource = remember { MutableInteractionSource() },
                    indication = null,
                    role = Role.Button,
                    onClick = onClick,
                ),
            ) {
                Row(
                    Modifier.padding(
                        horizontal = if (classic) 12.dp else 10.dp,
                        vertical = if (classic) 7.dp else 6.dp,
                    ),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(7.dp),
                ) {
                    PillIndicator(phase = current.phase, color = accentColor, classic = classic, still = still)
                    Text(
                        copy.lead,
                        color = if (current.phase == EdgePillPhase.RUNNING) Theme.ink else accentColor,
                        style = if (classic) plain(12, FontWeight.SemiBold) else mono(12, FontWeight.SemiBold),
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f, fill = false),
                    )
                    Text(
                        if (classic) "·" else "/",
                        color = Theme.inkDim,
                        style = mono(11),
                    )
                    Text(
                        copy.capability,
                        color = Theme.ink,
                        style = code(12, FontWeight.Medium),
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                    copy.badge?.let { badge ->
                        Box(
                            Modifier
                                .background(
                                    if (classic) accentColor.copy(alpha = 0.16f) else accentColor,
                                    if (classic) RoundedCornerShape(999.dp) else RectangleShape,
                                )
                                .padding(horizontal = 5.dp, vertical = 1.dp),
                        ) {
                            Text(
                                badge,
                                color = if (classic) accentColor else Theme.base,
                                style = mono(10, FontWeight.Bold),
                                maxLines = 1,
                            )
                        }
                    }
                    if (copy.trailing.isNotEmpty()) {
                        Text(
                            copy.trailing,
                            color = if (current.phase == EdgePillPhase.BLOCKED) accentColor else Theme.secondaryInk,
                            style = mono(11, FontWeight.Medium),
                            maxLines = 1,
                        )
                    }
                    if (classic) {
                        Text("›", color = Theme.inkDim, style = plain(13))
                    }
                }
                if (classic && current.phase == EdgePillPhase.RUNNING) {
                    RunningShimmerBar(color = accentColor, still = still)
                }
            }
        }
    }
}

@Composable
private fun PillIndicator(
    phase: EdgePillPhase,
    color: Color,
    classic: Boolean,
    still: Boolean,
) {
    val pulseAlpha = if (phase == EdgePillPhase.RUNNING && !still) {
        val transition = rememberInfiniteTransition(label = "edgePillPulse")
        val a by transition.animateFloat(
            initialValue = 0.35f,
            targetValue = 1.0f,
            animationSpec = infiniteRepeatable(
                animation = tween(650, easing = LinearEasing),
                repeatMode = RepeatMode.Reverse,
            ),
            label = "edgePillPulseAlpha",
        )
        a
    } else {
        1.0f
    }
    when (phase) {
        EdgePillPhase.RUNNING -> Box(
            Modifier
                .size(if (classic) 7.dp else 6.dp)
                .background(color.copy(alpha = pulseAlpha), if (classic) CircleShape else RectangleShape),
        )
        EdgePillPhase.DONE -> Box(
            Modifier
                .size(if (classic) 14.dp else 12.dp)
                .background(color.copy(alpha = if (classic) 0.18f else 1f), if (classic) CircleShape else RectangleShape),
            contentAlignment = Alignment.Center,
        ) {
            Text(
                "✓",
                color = if (classic) color else Theme.base,
                style = mono(10, FontWeight.Bold),
            )
        }
        EdgePillPhase.BLOCKED -> Box(
            Modifier
                .size(if (classic) 14.dp else 12.dp)
                .background(color.copy(alpha = if (classic) 0.18f else 1f), if (classic) CircleShape else RectangleShape),
            contentAlignment = Alignment.Center,
        ) {
            Text(
                "!",
                color = if (classic) color else Theme.base,
                style = mono(10, FontWeight.Bold),
            )
        }
    }
}

@Composable
private fun RunningShimmerBar(color: Color, still: Boolean) {
    val fraction = if (still) {
        0.5f
    } else {
        val transition = rememberInfiniteTransition(label = "edgePillShimmer")
        val f by transition.animateFloat(
            initialValue = 0f,
            targetValue = 1f,
            animationSpec = infiniteRepeatable(
                animation = tween(1_100, easing = LinearEasing),
                repeatMode = RepeatMode.Restart,
            ),
            label = "edgePillShimmerPos",
        )
        f
    }
    Canvas(Modifier.fillMaxWidth().height(2.dp)) {
        val w = size.width
        if (w <= 0f) return@Canvas
        if (still) {
            drawRect(color = color.copy(alpha = 0.35f))
        } else {
            val segW = w * 0.42f
            val startX = (w + segW) * fraction - segW
            drawRect(
                brush = Brush.horizontalGradient(
                    colors = listOf(Color.Transparent, color.copy(alpha = 0.85f), Color.Transparent),
                    startX = startX,
                    endX = startX + segW,
                ),
                topLeft = Offset(0f, 0f),
                size = size,
            )
        }
    }
}
