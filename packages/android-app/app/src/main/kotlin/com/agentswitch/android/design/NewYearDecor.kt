package com.agentswitch.android.design

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.State
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.RectangleShape
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.rotate
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
import com.agentswitch.android.LocalCovered
import com.agentswitch.android.LocalTabActive
import com.agentswitch.android.demo.LocalDemo
import com.agentswitch.kit.design.HolidayTheme
import kotlinx.coroutines.delay
import kotlin.math.PI
import kotlin.math.cos
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.pow
import kotlin.math.roundToInt
import kotlin.math.sin
import kotlin.math.sqrt

// New Year's Day restrained holiday decorations (`new-year-design-spec.md` S1 + L1 & performance guard #7511):
// 1. Midnight starlight / L1 morning-mist cool-blue NavBar sky backdrop with restrained aerial fireworks
//    (`NewYearBarBackdrop` — drawn strictly BEHIND NavBar/PageBar, split left/right clear of center title,
//    clipped to the top bar sky so foreground cards/messages stay 100% unobstructed; static serene star-burst
//    in Reduce Motion / Battery Saver / demo / paused / covered / inactive tab).
// 2. 1px champagne gold wire garland with slow-breathing (>=5s) micro-diamonds (`NewYearGarlandBar`).
// 3. Dynamic year header pill (`★ 2027` in Classic, `* 2027 *` in Pixel; `NewYearHeaderBadge`).
// 4. Delicate 1.25dp champagne gold top hairline + tiny corner 4-point star (`NewYearGoldCap`, Classic & Pixel).
// 5. S1 Starlight twin-star hairpin ornament (`NewYearStarOrnament`, Classic curved twin-stars + bead; Pixel 8×5 grid).
//
// Performance contract (#7511):
// - Clock gated strictly on `Lifecycle.State.RESUMED`, `!LocalCovered`, `LocalTabActive`, `!reduceMotion()`, `!powerSave`, `!demo`.
// - Calm ~12.5 fps (`delay(80L)`), read strictly inside `Canvas` draw scope (0 Compose recompositions).
// - Zero per-frame heap allocations in animated `Canvas` blocks (pre-allocated `Path`, `Brush`, `Stroke`, primitive tables).

private data class StarSeed(val xFrac: Float, val yFrac: Float, val radiusDp: Float, val alpha: Float)

private val barStars = listOf(
    StarSeed(0.08f, 0.26f, 2.8f, 0.68f),
    StarSeed(0.19f, 0.74f, 1.8f, 0.48f),
    StarSeed(0.39f, 0.24f, 2.4f, 0.58f),
    StarSeed(0.61f, 0.26f, 2.6f, 0.62f),
    StarSeed(0.89f, 0.72f, 1.8f, 0.48f),
    StarSeed(0.94f, 0.28f, 2.4f, 0.58f),
)

private data class FireworkBurst(
    val xFrac: Float,
    val yFrac: Float,
    val radiusDp: Float,
    val periodSec: Float,
    val phaseSec: Float,
    val staticProgress: Float,
    val rays: Int,
    val paletteIndex: Int,
)

// Split left & right in the top bar sky behind NavBar, avoiding the centered title (`0.36..0.64`) and status bar icons.
private val fireworkBursts = listOf(
    FireworkBurst(0.28f, 0.62f, 14.5f, 5.8f, 0.4f, 0.40f, 12, 0), // Left sky: champagne gold
    FireworkBurst(0.72f, 0.60f, 14.0f, 6.4f, 2.4f, 0.48f, 10, 1), // Right sky: vermilion + gold
    FireworkBurst(0.81f, 0.64f, 11.5f, 6.0f, 4.2f, 0.72f, 10, 2), // Right-outer sky (live stagger; rests in static frame)
)

// Flat `(dx, dy)` pairs for 8-direction pixel fireworks (zero per-frame array/Pair allocations).
private val pixelFireworkDirs = intArrayOf(
    1, 0, -1, 0, 0, 1, 0, -1,
    1, 1, 1, -1, -1, 1, -1, -1,
)

private val darkFireworkPrimary = arrayOf(Color(0xFFF5C451), Color(0xFFFF5A6E), Color(0xFF6AD8FF))
private val darkFireworkTip = arrayOf(Color(0xFFFFF6DC), Color(0xFFF5C451), Color(0xFFEAF8FF))
private val lightFireworkPrimary = arrayOf(Color(0xFFC68A1C), Color(0xFFC93545), Color(0xFF24468E))
private val lightFireworkTip = arrayOf(Color(0xFFE5AC2E), Color(0xFFE05262), Color(0xFF3D66B8))

private val darkGarlandGems = arrayOf(Color(0xFFF5C451), Color(0xFFFFF5D8), Color(0xFFFF5A6E), Color(0xFF6AD8FF))
private val lightGarlandGems = arrayOf(Color(0xFFC68A1C), Color(0xFFC93545), Color(0xFF24468E), Color(0xFFD49B24))

/** Strict `RESUMED`-only clock for New Year garland & fireworks: 0 ticks when paused/covered/inactive/power-save/reduced-motion/demo. */
@Composable
private fun rememberNewYearClock(): State<Float> {
    val reduced = reduceMotion()
    val demo = LocalDemo.current
    val still = reduced || demo || LocalCovered.current || !LocalTabActive.current || rememberPowerSaveMode()
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val state = remember { mutableFloatStateOf(0f) }
    LaunchedEffect(still, reduced, demo, lifecycle) {
        if (still) {
            if (demo || reduced) state.floatValue = 0f
            return@LaunchedEffect
        }
        lifecycle.repeatOnLifecycle(Lifecycle.State.RESUMED) {
            var last = System.nanoTime()
            while (true) {
                delay(80L)
                val now = System.nanoTime()
                val dt = ((now - last) / 1_000_000_000f).coerceIn(0f, 0.25f)
                last = now
                state.floatValue = (state.floatValue + dt) % 3600f
            }
        }
    }
    return state
}

/** Draws a crisp 4-point concave sparkle star (Classic vector or Pixel integer cross). */
internal fun DrawScope.drawFourPointStar(
    center: Offset,
    radius: Float,
    color: Color,
    classic: Boolean,
    path: Path? = null,
) {
    if (classic) {
        val p = buildCurvedFourPointStarPath(center, radius, waistRatio = 0.26f, target = path ?: Path())
        drawPath(p, color)
    } else {
        val px = max(1f, (1.5f.dp.toPx()).roundToInt().toFloat())
        val sx = floor(center.x / px) * px
        val sy = floor(center.y / px) * px
        val arm = max(1, (radius / px).roundToInt().coerceAtMost(2))
        drawRect(color, Offset(sx, sy), Size(px, px))
        for (d in 1..arm) {
            val fade = if (d == arm && arm > 1) color.copy(alpha = color.alpha * 0.65f) else color
            drawRect(fade, Offset(sx + d * px, sy), Size(px, px))
            drawRect(fade, Offset(sx - d * px, sy), Size(px, px))
            drawRect(fade, Offset(sx, sy + d * px), Size(px, px))
            drawRect(fade, Offset(sx, sy - d * px), Size(px, px))
        }
    }
}

/** Builds a smooth concave 4-point sparkle star whose 45-degree inner waist hits `outerR * waistRatio`. */
private fun buildCurvedFourPointStarPath(
    center: Offset,
    outerR: Float,
    waistRatio: Float,
    target: Path,
): Path {
    // Cubic Bezier from (0,-R) to (R,0) with controls (0,-k*R) and (k*R,0) reaches midpoint
    // (0.125 + 0.375*k)*R on both axes, so distance = sqrt(2)*(0.125 + 0.375*k)*R == waistRatio*R.
    val k = ((waistRatio / sqrt(2f)) - 0.125f) / 0.375f
    val c = outerR * k.coerceIn(0.02f, 0.45f)
    val cx = center.x
    val cy = center.y
    target.reset()
    target.moveTo(cx, cy - outerR)
    target.cubicTo(cx, cy - c, cx + c, cy, cx + outerR, cy)
    target.cubicTo(cx + c, cy, cx, cy + c, cx, cy + outerR)
    target.cubicTo(cx, cy + c, cx - c, cy, cx - outerR, cy)
    target.cubicTo(cx - c, cy, cx, cy - c, cx, cy - outerR)
    target.close()
    return target
}

/**
 * 1. Midnight starlight / L1 morning-mist cool-blue wash + restrained aerial fireworks behind NavBar/PageBar.
 * Strictly clipped to the top bar sky (`clipToBounds()`) and drawn behind bar titles/actions so foreground cards
 * and messages stay 100% unobstructed; zero per-frame heap allocations (#7511).
 */
@Composable
internal fun NewYearBarBackdrop(modifier: Modifier = Modifier) {
    val dark = Theme.isDark
    val classic = LocalLook.current.isClassic
    val clock = rememberNewYearClock()
    val density = LocalDensity.current
    val skyBrush = remember(dark) {
        if (dark) {
            Brush.verticalGradient(
                colorStops = arrayOf(
                    0f to Color(0xFF162242).copy(alpha = 0.84f),
                    0.72f to Color(0xFF0E152B).copy(alpha = 0.40f),
                    1f to Color.Transparent,
                ),
            )
        } else {
            Brush.verticalGradient(
                colorStops = arrayOf(
                    0f to Color(0xFFD9E4F5).copy(alpha = 0.86f),
                    0.75f to Color(0xFFECF1FA).copy(alpha = 0.44f),
                    1f to Color.Transparent,
                ),
            )
        }
    }
    val rayStroke = remember(density) { Stroke(width = max(1f, with(density) { 1.15.dp.toPx() }), cap = StrokeCap.Round) }
    val reusablePath = remember { Path() }
    val primaries = if (dark) darkFireworkPrimary else lightFireworkPrimary
    val tips = if (dark) darkFireworkTip else lightFireworkTip

    Canvas(modifier.clipToBounds().clearAndSetSemantics { }) {
        drawRect(skyBrush)
        val starBase = if (dark) Color(0xFFF5C451) else Color(0xFFC68A1C)
        for (s in barStars) {
            drawFourPointStar(
                center = Offset(s.xFrac * size.width, s.yFrac * size.height),
                radius = s.radiusDp.dp.toPx(),
                color = starBase.copy(alpha = (if (dark) 0.42f else 0.34f) * s.alpha),
                classic = classic,
                path = reusablePath,
            )
        }

        val t = clock.value
        val unit = max(1f, (1.5f.dp.toPx()).roundToInt().toFloat())
        val droopScale = 5.5.dp.toPx()
        val tipR = 1.45.dp.toPx()
        val coreR = 1.75.dp.toPx()

        for (b in fireworkBursts) {
            val cycle = if (t == 0f) b.staticProgress else ((t + b.phaseSec) % b.periodSec) / b.periodSec
            // 0.00..0.30 bloom, 0.30..0.64 willow droop & fade, 0.64..1.00 quiet rest
            if (cycle >= 0.66f) continue
            val idx = b.paletteIndex % 3
            val primary = primaries[idx]
            val tipColor = tips[idx]
            val center = Offset(b.xFrac * size.width, b.yFrac * size.height)
            val maxR = b.radiusDp.dp.toPx()

            val bloomPhase = (cycle / 0.30f).coerceIn(0f, 1f)
            val fadePhase = ((cycle - 0.30f) / 0.36f).coerceIn(0f, 1f)
            val easedExpand = 1f - (1f - bloomPhase).pow(3)
            val radius = maxR * (0.25f + 0.75f * easedExpand + 0.12f * fadePhase)
            val droop = fadePhase * fadePhase * droopScale
            val maxAlpha = if (classic) (if (dark) 0.58f else 0.54f) else (if (dark) 0.72f else 0.64f)
            val alpha = if (cycle < 0.06f) {
                cycle / 0.06f
            } else {
                1f - fadePhase * fadePhase
            }.coerceIn(0f, 1f) * maxAlpha

            if (classic) {
                drawClassicFirework(center, radius, droop, b.rays, primary, tipColor, alpha, dark, reusablePath, rayStroke, tipR, coreR)
            } else {
                drawPixelFirework(center, radius, droop, bloomPhase, fadePhase, primary, tipColor, alpha, unit)
            }
        }
    }
}

/** 2. Delicate 1px champagne gold wire garland with slow-breathing (>=5s) micro-diamonds (zero per-frame allocs). */
@Composable
internal fun NewYearGarlandBar(modifier: Modifier = Modifier) {
    val dark = Theme.isDark
    val classic = LocalLook.current.isClassic
    val lineColor = Theme.line
    val clock = rememberNewYearClock()
    val density = LocalDensity.current
    val wireStroke = remember(density) { Stroke(width = with(density) { 1.dp.toPx() }, cap = StrokeCap.Round) }
    val wirePath = remember { Path() }
    val diamondPath = remember { Path() }
    val gems = if (dark) darkGarlandGems else lightGarlandGems
    val barHeight = if (classic) 12.dp else 8.dp
    Canvas(modifier.fillMaxWidth().height(barHeight).clearAndSetSemantics { }) {
        val t = clock.value
        drawLine(lineColor, Offset(0f, 0.5f), Offset(size.width, 0.5f), strokeWidth = 1f)
        if (classic) {
            val wireGold = if (dark) Color(0xFFD4AF5A).copy(alpha = 0.45f) else Color(0xFFB89342).copy(alpha = 0.40f)
            val spacing = 28.dp.toPx()
            val count = max(6, (size.width / spacing).toInt() + 1)
            val step = size.width / count
            val wireTop = 1.2.dp.toPx()
            val sag = 3.6.dp.toPx()
            wirePath.reset()
            wirePath.moveTo(0f, wireTop)
            for (i in 0 until count) {
                val x0 = i * step
                val x1 = (i + 1) * step
                wirePath.quadraticTo((x0 + x1) * 0.5f, wireTop + sag, x1, wireTop)
            }
            drawPath(wirePath, wireGold, style = wireStroke)
            val r = 2.6.dp.toPx()
            val omega = (2.0 * PI / 5.4).toFloat()
            for (i in 0 until count) {
                val cx = (i + 0.5f) * step
                val wireY = wireTop + sag * 0.5f
                val cy = wireY + r * 1.15f
                val breath = if (t == 0f) 0.86f else 0.72f + 0.28f * (0.5f + 0.5f * sin(t * omega + i * 0.9f))
                val gem = gems[i % gems.size]
                val center = Offset(cx, cy)
                // Soft concentric glow halo (zero Brush allocation per frame)
                drawCircle(gem.copy(alpha = (if (dark) 0.14f else 0.10f) * breath), radius = r * 2.3f, center = center)
                drawCircle(gem.copy(alpha = (if (dark) 0.26f else 0.18f) * breath), radius = r * 1.45f, center = center)
                diamondPath.reset()
                diamondPath.moveTo(cx, cy - r)
                diamondPath.lineTo(cx + r * 0.72f, cy)
                diamondPath.lineTo(cx, cy + r)
                diamondPath.lineTo(cx - r * 0.72f, cy)
                diamondPath.close()
                drawPath(diamondPath, gem.copy(alpha = breath))
                drawCircle(Color.White.copy(alpha = 0.65f * breath), radius = r * 0.24f, center = Offset(cx, cy - r * 0.2f))
            }
        } else {
            val unit = max(1f, 1.dp.toPx().roundToInt().toFloat())
            val wireY = (2.dp.toPx()).roundToInt().toFloat()
            val pixelWire = if (dark) Color(0xFF334266) else Color(0xFFCCD7E8)
            drawRect(pixelWire, Offset(0f, wireY), Size(size.width, unit))
            val spacing = 20.dp.toPx()
            val count = max(8, (size.width / spacing).toInt())
            val step = size.width / count
            val omega = (2.0 * PI / 5.6).toFloat()
            for (i in 0 until count) {
                val cx = floor(((i + 0.5f) * step) / unit) * unit
                val top = wireY + unit
                val breath = if (t == 0f) 0.88f else 0.72f + 0.28f * (0.5f + 0.5f * sin(t * omega + i * 1.1f))
                val gem = gems[i % gems.size].copy(alpha = breath)
                // Crisp 3×3 pixel diamond
                drawRect(gem, Offset(cx, top), Size(unit, unit))
                drawRect(gem, Offset(cx - unit, top + unit), Size(unit * 3f, unit))
                drawRect(gem, Offset(cx, top + unit * 2f), Size(unit, unit))
                drawRect(Color.White.copy(alpha = 0.55f * breath), Offset(cx, top + unit), Size(unit, unit))
            }
        }
    }
}

private fun DrawScope.drawClassicFirework(
    center: Offset,
    radius: Float,
    droop: Float,
    rays: Int,
    primary: Color,
    tipColor: Color,
    alpha: Float,
    dark: Boolean,
    rayPath: Path,
    rayStroke: Stroke,
    tipR: Float,
    coreR: Float,
) {
    // Soft concentric center glow (zero Brush allocation per frame)
    val glowAlpha = alpha * (if (dark) 0.24f else 0.14f)
    drawCircle(tipColor.copy(alpha = glowAlpha * 0.55f), radius = radius * 0.40f, center = center)
    drawCircle(tipColor.copy(alpha = glowAlpha), radius = radius * 0.22f, center = center)
    val trailColor = primary.copy(alpha = alpha * 0.68f)
    val tipPaint = tipColor.copy(alpha = alpha)
    for (i in 0 until rays) {
        val angle = (i.toDouble() / rays) * 2.0 * PI
        val dx = cos(angle).toFloat()
        val dy = sin(angle).toFloat()
        val sx = center.x + dx * radius * 0.16f
        val sy = center.y + dy * radius * 0.16f + droop * 0.18f
        val tx = center.x + dx * radius
        val ty = center.y + dy * radius + droop
        val cx = center.x + dx * radius * 0.62f
        val cy = center.y + dy * radius * 0.58f + droop * 0.32f
        rayPath.reset()
        rayPath.moveTo(sx, sy)
        rayPath.quadraticTo(cx, cy, tx, ty)
        drawPath(rayPath, trailColor, style = rayStroke)
        drawCircle(tipPaint, radius = tipR, center = Offset(tx, ty))
    }
    drawCircle(tipColor.copy(alpha = alpha * 0.90f), radius = coreR, center = center)
}

private fun DrawScope.drawPixelFirework(
    center: Offset,
    radius: Float,
    droop: Float,
    bloomPhase: Float,
    fadePhase: Float,
    primary: Color,
    tipColor: Color,
    alpha: Float,
    px: Float,
) {
    val sx = floor(center.x / px) * px
    val sy = floor(center.y / px) * px
    val droopPx = floor(droop / px) * px
    val innerDroopPx = floor(droopPx * 0.4f / px) * px
    val steps = max(2, (radius / px).roundToInt().coerceAtMost(6))
    val pxSize = Size(px, px)
    if (fadePhase < 0.55f) {
        drawRect(tipColor.copy(alpha = alpha * (1f - fadePhase)), Offset(sx, sy), pxSize)
    }
    val innerStep = max(1, (steps * 0.52f).roundToInt())
    val innerPaint = primary.copy(alpha = alpha * 0.75f)
    val outerPaint = tipColor.copy(alpha = alpha)
    var idx = 0
    while (idx < 8) {
        val dx = pixelFireworkDirs[idx * 2]
        val dy = pixelFireworkDirs[idx * 2 + 1]
        val diagScale = if (idx >= 4) 0.72f else 1f
        val outerD = max(1, (steps * diagScale).roundToInt())
        val innerD = max(1, (innerStep * diagScale).roundToInt())
        if (bloomPhase > 0.15f && fadePhase < 0.75f) {
            drawRect(innerPaint, Offset(sx + dx * innerD * px, sy + dy * innerD * px + innerDroopPx), pxSize)
        }
        if (bloomPhase > 0.35f) {
            drawRect(outerPaint, Offset(sx + dx * outerD * px, sy + dy * outerD * px + droopPx), pxSize)
        }
        idx++
    }
}

/** 3. Dynamic New Year header pill (`★ 2027` in Classic, `* 2027 *` in Pixel; champagne gold accent on both Dark & L1 Light). */
@Composable
internal fun NewYearHeaderBadge(modifier: Modifier = Modifier) {
    val classic = LocalLook.current.isClassic
    val dark = Theme.isDark
    val year = remember { HolidayTheme.displayNewYear() }
    val starPath = remember { Path() }
    val goldAccent = if (dark) Color(0xFFF5C451) else Color(0xFFC68A1C)
    val textTint = if (dark) Color(0xFFF5C451) else Color(0xFF8C5A05)
    if (classic) {
        val bg = if (dark) goldAccent.copy(alpha = 0.16f) else Color(0xFFFFFFFF).copy(alpha = 0.72f)
        val border = goldAccent.copy(alpha = if (dark) 0.44f else 0.50f)
        Row(
            modifier
                .background(bg, RoundedCornerShape(999.dp))
                .border(0.75.dp, border, RoundedCornerShape(999.dp))
                .padding(horizontal = 8.dp, vertical = 3.dp)
                .clearAndSetSemantics { },
            horizontalArrangement = Arrangement.spacedBy(4.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Canvas(Modifier.size(9.dp)) {
                drawFourPointStar(
                    center = Offset(size.width / 2f, size.height / 2f),
                    radius = size.minDimension * 0.48f,
                    color = goldAccent,
                    classic = true,
                    path = starPath,
                )
            }
            Text(
                text = "$year",
                color = textTint,
                style = plain(11, FontWeight.SemiBold).copy(lineHeight = 13.sp),
                maxLines = 1,
                softWrap = false,
            )
        }
    } else {
        val bg = if (dark) goldAccent.copy(alpha = 0.18f) else Color(0xFFFCFDFE).copy(alpha = 0.80f)
        Box(
            modifier
                .background(bg, RectangleShape)
                .border(1.dp, goldAccent.copy(alpha = if (dark) 0.65f else 0.68f), RectangleShape)
                .padding(horizontal = 6.dp, vertical = 2.dp)
                .clearAndSetSemantics { },
            contentAlignment = Alignment.Center,
        ) {
            Text(
                text = "* $year *",
                color = textTint,
                style = mono(10, FontWeight.SemiBold).copy(lineHeight = 12.sp),
                maxLines = 1,
                softWrap = false,
            )
        }
    }
}

/** 4. Delicate 1.25dp champagne gold top hairline + tiny top-right 4-point star (Classic & Pixel). */
@Composable
internal fun NewYearGoldCap(modifier: Modifier = Modifier, cornerRadius: Dp = 20.dp) {
    val dark = Theme.isDark
    val classic = LocalLook.current.isClassic
    val starPath = remember { Path() }
    Canvas(modifier.fillMaxWidth().height(8.dp).clearAndSetSemantics { }) {
        val inset = if (classic) (cornerRadius.toPx() * 0.45f).coerceAtMost(size.width * 0.14f) else 0f
        val left = inset
        val right = size.width - inset
        val gold = if (dark) Color(0xFFF5C451) else Color(0xFFC68A1C)
        val stroke = if (classic) 1.25.dp.toPx() else 1.dp.toPx()
        val lineBrush = Brush.horizontalGradient(
            colorStops = arrayOf(
                0f to gold.copy(alpha = if (dark) 0.25f else 0.22f),
                0.22f to gold.copy(alpha = if (dark) 0.85f else 0.78f),
                0.78f to gold.copy(alpha = if (dark) 0.85f else 0.78f),
                1f to gold.copy(alpha = if (dark) 0.25f else 0.22f),
            ),
            startX = left,
            endX = right,
        )
        drawLine(lineBrush, Offset(left, stroke * 0.6f), Offset(right, stroke * 0.6f), strokeWidth = stroke, cap = StrokeCap.Round)
        drawFourPointStar(
            center = Offset(right - 7.dp.toPx(), 4.dp.toPx()),
            radius = 2.6.dp.toPx(),
            color = gold.copy(alpha = if (dark) 0.90f else 0.82f),
            classic = classic,
            path = starPath,
        )
    }
}

// 8×5 Pixel twin-star hairpin grid (`new-year-design-spec.md` §2.6 S1):
// W = #FFFDF0, H = #FFE999 (Light #FFE07A), G = #F5C451 (Light #E5AC2E), D = #C98D1E (Light #B57A10).
private val pixelNewYearStarGrid = arrayOf(
    "..H.....",
    ".HGH..H.",
    "HGWGH.G.",
    ".HGH....",
    "..D.....",
)

/**
 * 5. S1 Starlight twin-star hairpin ornament (`new-year-design-spec.md` §2.6):
 * - Replaces hats completely; perches lightly along the avatar's upper-left arc (`side >= 18.dp`),
 *   keeping both the avatar face and the top-right `↺` rewind badge 100% unobstructed (`clip = false`).
 * - Classic: primary 4-point champagne star (`-130°`, `0.96R`, `r1=0.44R`, waist `0.22`, `-8°`) with soft golden halo,
 *   micro drop shadow, 3-stop vertical gold gradient & pearl core + companion star (`-92°`, `1.08R`, `r2=0.21R`, `+6°`)
 *   + warm gold micro bead (`-156°`, `1.06R`, `r3=0.068R`).
 * - Pixel: exact `8×5` pixel twin-star sprite anchored at top-left `(-1.5*px, -2.5*px)`.
 */
@Composable
internal fun NewYearStarOrnament(side: Dp, classic: Boolean, modifier: Modifier = Modifier) {
    if (side < 18.dp) return
    val dark = Theme.isDark
    if (classic) {
        val starPath = remember { Path() }
        val mainColors = remember(dark) {
            if (dark) {
                listOf(Color(0xFFFFF8D6), Color(0xFFF5C64C), Color(0xFFCE921E))
            } else {
                listOf(Color(0xFFFFE88A), Color(0xFFE8AE2A), Color(0xFFBC7E12))
            }
        }
        val companionColors = remember {
            listOf(Color(0xFFFFFAE0), Color(0xFFF4C452), Color(0xFFC88E20))
        }
        Canvas(
            modifier
                .graphicsLayer { clip = false }
                .size(side)
                .clearAndSetSemantics { },
        ) {
            val cx = size.width * 0.5f
            val cy = size.height * 0.5f
            val r = size.minDimension * 0.5f
            val shadowColor = Color(0xFF140E04).copy(alpha = if (dark) 0.28f else 0.20f)
            val shadowOffset = Offset(0f, 0.035f * r)

            // 1) Primary 4-point star at -130 deg, dist 0.96R
            val a1 = -130.0 * PI / 180.0
            val c1 = Offset(cx + cos(a1).toFloat() * 0.96f * r, cy + sin(a1).toFloat() * 0.96f * r)
            val r1 = 0.44f * r
            val haloColor = if (dark) Color(0xFFF5C64C) else Color(0xFFE8AE2A)
            val haloPeak = if (dark) 0.18f else 0.11f
            drawCircle(haloColor.copy(alpha = haloPeak * 0.42f), radius = r1 * 1.12f, center = c1)
            drawCircle(haloColor.copy(alpha = haloPeak * 0.72f), radius = r1 * 0.78f, center = c1)
            drawCircle(haloColor.copy(alpha = haloPeak), radius = r1 * 0.42f, center = c1)
            rotate(degrees = -8f, pivot = c1) {
                buildCurvedFourPointStarPath(c1 + shadowOffset, r1, waistRatio = 0.22f, target = starPath)
                drawPath(starPath, shadowColor)
                buildCurvedFourPointStarPath(c1, r1, waistRatio = 0.22f, target = starPath)
                drawPath(
                    starPath,
                    Brush.verticalGradient(mainColors, startY = c1.y - r1, endY = c1.y + r1),
                )
            }
            drawCircle(Color(0xFFFFFDF0).copy(alpha = 0.92f), radius = 0.16f * r1, center = c1)

            // 2) Companion small 4-point star at -92 deg, dist 1.08R
            val a2 = -92.0 * PI / 180.0
            val c2 = Offset(cx + cos(a2).toFloat() * 1.08f * r, cy + sin(a2).toFloat() * 1.08f * r)
            val r2 = 0.21f * r
            rotate(degrees = 6f, pivot = c2) {
                buildCurvedFourPointStarPath(c2 + shadowOffset, r2, waistRatio = 0.24f, target = starPath)
                drawPath(starPath, shadowColor)
                buildCurvedFourPointStarPath(c2, r2, waistRatio = 0.24f, target = starPath)
                drawPath(
                    starPath,
                    Brush.verticalGradient(companionColors, startY = c2.y - r2, endY = c2.y + r2),
                )
            }

            // 3) Warm gold micro bead at -156 deg, dist 1.06R
            val a3 = -156.0 * PI / 180.0
            val c3 = Offset(cx + cos(a3).toFloat() * 1.06f * r, cy + sin(a3).toFloat() * 1.06f * r)
            val beadColor = if (dark) Color(0xFFFFECA8).copy(alpha = 0.90f) else Color(0xFFD6981C).copy(alpha = 0.86f)
            drawCircle(beadColor, radius = 0.068f * r, center = c3)
        }
    } else {
        val pxDp = when {
            side >= 28.dp -> 2.0.dp
            side >= 22.dp -> 1.75.dp
            else -> 1.5.dp
        }
        Canvas(
            modifier
                .graphicsLayer { clip = false }
                .offset(x = -pxDp * 1.5f, y = -pxDp * 2.5f)
                .size(pxDp * 8f, pxDp * 5f)
                .clearAndSetSemantics { },
        ) {
            val cellW = size.width / 8f
            val cellH = size.height / 5f
            val cW = Color(0xFFFFFDF0)
            val cH = if (dark) Color(0xFFFFE999) else Color(0xFFFFE07A)
            val cG = if (dark) Color(0xFFF5C451) else Color(0xFFE5AC2E)
            val cD = if (dark) Color(0xFFC98D1E) else Color(0xFFB57A10)
            for (y in pixelNewYearStarGrid.indices) {
                val row = pixelNewYearStarGrid[y]
                for (x in row.indices) {
                    val color = when (row[x]) {
                        'W' -> cW
                        'H' -> cH
                        'G' -> cG
                        'D' -> cD
                        else -> continue
                    }
                    drawRect(
                        color = color,
                        topLeft = Offset(x * cellW, y * cellH),
                        size = Size(cellW + 0.35f, cellH + 0.35f),
                    )
                }
            }
        }
    }
}
