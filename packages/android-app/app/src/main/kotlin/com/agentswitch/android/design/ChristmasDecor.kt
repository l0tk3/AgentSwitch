package com.agentswitch.android.design

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.PowerManager
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.State
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.RectangleShape
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.core.content.ContextCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
import com.agentswitch.android.LocalCovered
import com.agentswitch.android.LocalTabActive
import com.agentswitch.android.demo.LocalDemo
import kotlinx.coroutines.delay
import kotlin.math.PI
import kotlin.math.cos
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.roundToInt
import kotlin.math.sin

// Christmas holiday decorations (mirrors Mac ChristmasDecor.swift across Classic/Pixel × Light/Dark):
// 1. Winter sky wash & crisp snowflakes (especially vivid in Light mode!) — non-interactive, never in raw terminal.
// 2. Delicate fairy lights strip under NavBar / Simple View PageBar.
// 3. Compact holiday header badge (`❄ Merry Christmas` in Classic, `* XMAS *` in Pixel).
// 4. Organic thin snowdrift cap along Classic compose box top edge.
// 5. Santa hats on EVERY room member avatar (Classic vector + Pixel 12×8), left-drooping clear of top-right `↺`.

private data class FlakeSeed(
    val xFrac: Float,
    val yFrac: Float,
    val radiusDp: Float,
    val star: Boolean,
    val speed: Float,
    val phase: Float,
    val alpha: Float,
)

private val headerFlakes = listOf(
    FlakeSeed(0.08f, 0.36f, 4.2f, true, 0.040f, 0.3f, 0.85f),
    FlakeSeed(0.19f, 0.72f, 2.1f, false, 0.032f, 1.4f, 0.70f),
    FlakeSeed(0.31f, 0.28f, 3.6f, true, 0.038f, 2.1f, 0.80f),
    FlakeSeed(0.45f, 0.66f, 2.2f, false, 0.028f, 0.9f, 0.65f),
    FlakeSeed(0.58f, 0.32f, 4.4f, true, 0.042f, 3.2f, 0.85f),
    FlakeSeed(0.71f, 0.70f, 2.0f, false, 0.030f, 4.1f, 0.68f),
    FlakeSeed(0.83f, 0.26f, 3.8f, true, 0.036f, 1.8f, 0.82f),
    FlakeSeed(0.93f, 0.62f, 2.2f, false, 0.034f, 5.0f, 0.70f),
)

private val skyFlakes = listOf(
    FlakeSeed(0.06f, 0.18f, 5.2f, true, 0.048f, 0.2f, 0.92f),
    FlakeSeed(0.14f, 0.56f, 2.4f, false, 0.036f, 1.1f, 0.76f),
    FlakeSeed(0.22f, 0.24f, 4.4f, true, 0.042f, 2.4f, 0.84f),
    FlakeSeed(0.29f, 0.74f, 2.1f, false, 0.030f, 0.8f, 0.66f),
    FlakeSeed(0.37f, 0.14f, 3.8f, true, 0.046f, 3.1f, 0.82f),
    FlakeSeed(0.44f, 0.48f, 2.6f, false, 0.034f, 4.5f, 0.74f),
    FlakeSeed(0.52f, 0.28f, 5.0f, true, 0.044f, 1.7f, 0.90f),
    FlakeSeed(0.61f, 0.66f, 2.2f, false, 0.032f, 2.9f, 0.68f),
    FlakeSeed(0.69f, 0.18f, 4.2f, true, 0.040f, 5.2f, 0.84f),
    FlakeSeed(0.77f, 0.52f, 2.5f, false, 0.038f, 0.6f, 0.74f),
    FlakeSeed(0.85f, 0.22f, 4.8f, true, 0.045f, 3.8f, 0.88f),
    FlakeSeed(0.93f, 0.62f, 2.3f, false, 0.033f, 2.2f, 0.72f),
    FlakeSeed(0.11f, 0.84f, 1.9f, false, 0.028f, 4.8f, 0.56f),
    FlakeSeed(0.48f, 0.82f, 3.4f, true, 0.035f, 1.3f, 0.64f),
    FlakeSeed(0.80f, 0.86f, 1.9f, false, 0.029f, 5.7f, 0.58f),
)

/**
 * Power-friendly snow animation clock (read ONLY inside `Canvas` draw scope so it triggers zero recompositions):
 * - Completely static (0 CPU / 0 wakeups) in Reduce Motion, Android Battery Saver, demo mode, hidden tabs, or covered pages.
 * - Bound to `Lifecycle.State.STARTED` so backgrounding or screen-off immediately halts ticks.
 * - Uses calm ~12.5 fps (`delay(80L)`) instead of 60/120Hz Choreographer polling.
 */
@Composable
internal fun rememberPowerSaveMode(): Boolean {
    val context = LocalContext.current
    val pm = remember(context) { context.getSystemService(PowerManager::class.java) }
    var powerSave by remember(pm) { mutableStateOf(pm?.isPowerSaveMode == true) }
    DisposableEffect(context, pm) {
        if (pm == null) return@DisposableEffect onDispose { }
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(ctx: Context?, intent: Intent?) {
                powerSave = pm.isPowerSaveMode
            }
        }
        ContextCompat.registerReceiver(
            context,
            receiver,
            IntentFilter(PowerManager.ACTION_POWER_SAVE_MODE_CHANGED),
            ContextCompat.RECEIVER_NOT_EXPORTED,
        )
        powerSave = pm.isPowerSaveMode
        onDispose { runCatching { context.unregisterReceiver(receiver) } }
    }
    return powerSave
}

@Composable
private fun rememberSnowClock(): State<Float> {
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
        lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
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

/** Winter-sky gradient wash + soft snowflakes behind `NavBar` and status bar (non-interactive). */
@Composable
fun ChristmasBarBackdrop(modifier: Modifier = Modifier) {
    if (Theme.isNewYear) {
        NewYearBarBackdrop(modifier)
        return
    }
    if (!Theme.isChristmas) return
    val dark = Theme.isDark
    val classic = LocalLook.current.isClassic
    val clock = rememberSnowClock()
    Canvas(modifier.clearAndSetSemantics { }) {
        val sky = if (dark) {
            Brush.verticalGradient(
                colorStops = arrayOf(
                    0f to Color(0xFF162A20).copy(alpha = 0.72f),
                    0.72f to Color(0xFF112018).copy(alpha = 0.28f),
                    1f to Color.Transparent,
                ),
            )
        } else {
            val top = if (classic) Color(0xFFCDE0F3) else Color(0xFFD2E2F3)
            val mid = if (classic) Color(0xFFE5EFFA) else Color(0xFFE7F0FA)
            Brush.verticalGradient(
                colorStops = arrayOf(
                    0f to top.copy(alpha = 0.78f),
                    0.75f to mid.copy(alpha = 0.42f),
                    1f to Color.Transparent,
                ),
            )
        }
        drawRect(sky)
        drawSnowFlakes(headerFlakes, clock.value, dark = dark, classic = classic, edgeFade = false)
    }
}

/**
 * Top atmospheric winter-sky wash & visible snowflakes over the top band (~84dp) of non-terminal pages.
 * Light mode uses a cool sky-blue wash + shadowed white 6-pointed snowflakes & frosted ice-blue particles
 * so snow stands out clearly against crisp white surfaces.
 */
@Composable
fun ChristmasSkySnowOverlay(modifier: Modifier = Modifier, height: Dp = 84.dp) {
    if (!Theme.isChristmas) return
    val dark = Theme.isDark
    val classic = LocalLook.current.isClassic
    val clock = rememberSnowClock()
    Canvas(modifier.fillMaxWidth().height(height).clearAndSetSemantics { }) {
        val wash = if (dark) {
            Brush.verticalGradient(
                colorStops = arrayOf(
                    0f to Color(0xFF162A20).copy(alpha = 0.60f),
                    0.55f to Color(0xFF12231A).copy(alpha = 0.20f),
                    1f to Color.Transparent,
                ),
            )
        } else {
            Brush.verticalGradient(
                colorStops = arrayOf(
                    0f to Color(0xFFD2E3F4).copy(alpha = 0.56f),
                    0.50f to Color(0xFFE6F0FA).copy(alpha = 0.24f),
                    1f to Color.Transparent,
                ),
            )
        }
        drawRect(wash)
        drawSnowFlakes(skyFlakes, clock.value, dark = dark, classic = classic, edgeFade = true)
    }
}

private fun DrawScope.drawSnowFlakes(
    seeds: List<FlakeSeed>,
    t: Float,
    dark: Boolean,
    classic: Boolean,
    edgeFade: Boolean,
) {
    val unit = max(1f, 1.dp.toPx().roundToInt().toFloat())
    for (f in seeds) {
        val yNorm = ((f.yFrac + t * f.speed) % 1f + 1f) % 1f
        val swayPx = if (t == 0f) 0f else sin(t * 0.9f + f.phase) * 5.dp.toPx()
        val cx = (f.xFrac * size.width + swayPx).coerceIn(4f, (size.width - 4f).coerceAtLeast(4f))
        val cy = yNorm * size.height
        val fade = if (edgeFade) (1f - (yNorm * yNorm * 0.72f)).coerceIn(0.18f, 1f) else 1f
        val a = f.alpha * fade
        if (classic) {
            val r = f.radiusDp.dp.toPx()
            if (f.star) {
                drawVectorSnowflake(Offset(cx, cy), r, dark = dark, alpha = a)
            } else {
                val dotColor = if (dark) Color.White.copy(alpha = 0.28f * a) else Color(0xFF7BA3CB).copy(alpha = 0.52f * a)
                drawCircle(dotColor, radius = r, center = Offset(cx, cy))
                if (!dark) {
                    drawCircle(Color.White.copy(alpha = 0.85f * a), radius = r * 0.58f, center = Offset(cx, cy))
                }
            }
        } else {
            // Pixel mode: snapped integer 2×2 and 5×5 sprites.
            val px = max(unit, (1.5f.dp.toPx()).roundToInt().toFloat())
            val sx = floor(cx / px) * px
            val sy = floor(cy / px) * px
            if (f.star) {
                val core = if (dark) Color(0xFFEEF6F2).copy(alpha = 0.34f * a) else Color.White.copy(alpha = 0.92f * a)
                val shade = if (dark) Color(0xFF7BA691).copy(alpha = 0.20f * a) else Color(0xFF7BA3CB).copy(alpha = 0.62f * a)
                // 5×5 pixel snowflake cross + diagonals
                val coords = arrayOf(
                    0 to -2, 0 to 2, -2 to 0, 2 to 0,
                    -1 to -1, 1 to -1, -1 to 1, 1 to 1,
                )
                for ((dx, dy) in coords) {
                    drawRect(shade, Offset(sx + dx * px, sy + dy * px), Size(px, px))
                }
                val inner = arrayOf(0 to 0, 0 to -1, 0 to 1, -1 to 0, 1 to 0)
                for ((dx, dy) in inner) {
                    drawRect(core, Offset(sx + dx * px, sy + dy * px), Size(px, px))
                }
            } else {
                val dot = if (dark) Color.White.copy(alpha = 0.22f * a) else Color(0xFF7BA3CB).copy(alpha = 0.48f * a)
                drawRect(dot, Offset(sx, sy), Size(px * 2f, px * 2f))
            }
        }
    }
}

private fun DrawScope.drawVectorSnowflake(center: Offset, radius: Float, dark: Boolean, alpha: Float) {
    val mainColor = if (dark) Color.White.copy(alpha = 0.30f * alpha) else Color.White.copy(alpha = 0.96f * alpha)
    val shadowColor = if (dark) Color(0xFF9AC5B0).copy(alpha = 0.14f * alpha) else Color(0xFF84A8CE).copy(alpha = 0.62f * alpha)
    val mainStroke = max(1.1f, radius * 0.20f)
    val outlineStroke = mainStroke + 1.4f.dp.toPx()

    fun arms(color: Color, stroke: Float, offset: Offset = Offset.Zero) {
        for (i in 0 until 6) {
            val angle = (i * 60.0) * PI / 180.0
            val dx = cos(angle).toFloat()
            val dy = sin(angle).toFloat()
            val start = center + offset
            val tip = Offset(start.x + dx * radius, start.y + dy * radius)
            drawLine(color, start, tip, strokeWidth = stroke, cap = StrokeCap.Round)
            // Small side crystal branches at 62% of arm length.
            val bx = start.x + dx * radius * 0.62f
            val by = start.y + dy * radius * 0.62f
            val branchLen = radius * 0.32f
            for (side in listOf(-1f, 1f)) {
                val bAngle = angle + side * (42.0 * PI / 180.0)
                drawLine(
                    color,
                    Offset(bx, by),
                    Offset(bx + cos(bAngle).toFloat() * branchLen, by + sin(bAngle).toFloat() * branchLen),
                    strokeWidth = stroke * 0.8f,
                    cap = StrokeCap.Round,
                )
            }
        }
    }
    arms(shadowColor, outlineStroke, Offset(0f, 0.5f.dp.toPx()))
    arms(mainColor, mainStroke)
}

/**
 * Delicate fairy lights strip hanging cleanly under `NavBar` / Simple View `PageBar`.
 * Classic: curved scalloped wire with softly glowing crimson/gold/pine/ice bulbs.
 * Pixel: crisp 8dp strip of snapped `4×4` holiday pixel bulbs.
 */
@Composable
fun ChristmasFairyLightsBar(modifier: Modifier = Modifier) {
    if (Theme.isNewYear) {
        NewYearGarlandBar(modifier)
        return
    }
    val dark = Theme.isDark
    val classic = LocalLook.current.isClassic
    val lineColor = Theme.line
    val bulbs = remember(dark) {
        if (dark) {
            listOf(Color(0xFFE5484D), Color(0xFFF5B942), Color(0xFF34C77B), Color(0xFFE8F3FF))
        } else {
            listOf(Color(0xFFC82834), Color(0xFFD98A00), Color(0xFF1E874B), Color(0xFF5A8EC4))
        }
    }
    val barHeight = if (classic) 13.dp else 8.dp
    Canvas(modifier.fillMaxWidth().height(barHeight).clearAndSetSemantics { }) {
        // Hair rule along top edge of strip so NavBar boundary stays crisp.
        drawLine(lineColor, Offset(0f, 0.5f), Offset(size.width, 0.5f), strokeWidth = 1f)
        if (classic) {
            val spacing = 26.dp.toPx()
            val count = max(6, (size.width / spacing).toInt() + 1)
            val step = size.width / count
            val wireTop = 1.5.dp.toPx()
            val sag = 4.2.dp.toPx()
            val wireColor = if (dark) Color.White.copy(alpha = 0.22f) else Color(0xFF354A60).copy(alpha = 0.24f)
            val wirePath = Path().apply {
                moveTo(0f, wireTop)
                for (i in 0 until count) {
                    val x0 = i * step
                    val x1 = (i + 1) * step
                    quadraticTo((x0 + x1) * 0.5f, wireTop + sag, x1, wireTop)
                }
            }
            drawPath(wirePath, wireColor, style = Stroke(width = 1.dp.toPx(), cap = StrokeCap.Round))
            val bulbRx = 2.4.dp.toPx()
            val bulbRy = 3.2.dp.toPx()
            val capW = 2.6.dp.toPx()
            val capH = 1.5.dp.toPx()
            val capColor = if (dark) Color(0xFF33473C) else Color(0xFF455A6E)
            for (i in 0 until count) {
                val cx = (i + 0.5f) * step
                val wireY = wireTop + sag * 0.5f
                val bulbColor = bulbs[i % bulbs.size]
                val cy = wireY + capH + bulbRy * 0.72f
                // Soft glow halo
                drawCircle(
                    brush = Brush.radialGradient(
                        colors = listOf(bulbColor.copy(alpha = if (dark) 0.42f else 0.26f), Color.Transparent),
                        center = Offset(cx, cy),
                        radius = bulbRy * 2.4f,
                    ),
                    radius = bulbRy * 2.4f,
                    center = Offset(cx, cy),
                )
                // Socket cap
                drawRect(capColor, Offset(cx - capW / 2f, wireY - 0.5f), Size(capW, capH))
                // Teardrop bulb
                drawOval(bulbColor, Offset(cx - bulbRx, cy - bulbRy), Size(bulbRx * 2f, bulbRy * 2f))
                // Tiny bright highlight
                drawCircle(
                    Color.White.copy(alpha = if (dark) 0.78f else 0.62f),
                    radius = bulbRx * 0.34f,
                    center = Offset(cx - bulbRx * 0.26f, cy - bulbRy * 0.26f),
                )
            }
        } else {
            val unit = max(1f, 1.dp.toPx().roundToInt().toFloat())
            val bulbPx = (3.dp.toPx()).roundToInt().toFloat().coerceAtLeast(3f * unit)
            val wireY = (2.dp.toPx()).roundToInt().toFloat()
            val wireColor = if (dark) Color.White.copy(alpha = 0.20f) else Color(0xFF455B72).copy(alpha = 0.26f)
            drawRect(wireColor, Offset(0f, wireY), Size(size.width, unit))
            val spacing = 18.dp.toPx()
            val count = max(8, (size.width / spacing).toInt())
            val step = size.width / count
            for (i in 0 until count) {
                val cx = floor(((i + 0.5f) * step) / unit) * unit
                val top = wireY + unit
                val bulbColor = bulbs[i % bulbs.size]
                // Crisp 1px aura
                drawRect(
                    bulbColor.copy(alpha = if (dark) 0.28f else 0.18f),
                    Offset(cx - bulbPx / 2f - unit, top - unit),
                    Size(bulbPx + 2f * unit, bulbPx + 2f * unit),
                )
                drawRect(bulbColor, Offset(cx - bulbPx / 2f, top), Size(bulbPx, bulbPx))
                drawRect(Color.White.copy(alpha = 0.60f), Offset(cx - bulbPx / 2f, top), Size(unit, unit))
            }
        }
    }
}

/** Compact holiday pill for top-level navigation bars (Christmas: `❄ Merry Christmas` / `* XMAS *`; New Year: `★ 2027` / `* 2027 *`). */
@Composable
fun ChristmasHeaderBadge(modifier: Modifier = Modifier) {
    if (Theme.isNewYear) {
        NewYearHeaderBadge(modifier)
        return
    }
    if (!Theme.isChristmas) return
    val classic = LocalLook.current.isClassic
    val dark = Theme.isDark
    val accent = Theme.signal
    if (classic) {
        val tint = if (dark) Color(0xFFFF8288) else accent
        val bg = accent.copy(alpha = if (dark) 0.18f else 0.10f)
        val border = accent.copy(alpha = if (dark) 0.42f else 0.28f)
        Row(
            modifier
                .background(bg, RoundedCornerShape(999.dp))
                .border(0.75.dp, border, RoundedCornerShape(999.dp))
                .padding(horizontal = 8.dp, vertical = 3.dp)
                .clearAndSetSemantics { },
            horizontalArrangement = Arrangement.spacedBy(4.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            // Crisp monochrome vector snowflake (avoids OEM color-emoji blue ❄️ mismatch on Android).
            Canvas(Modifier.size(10.dp)) {
                val c = Offset(size.width / 2f, size.height / 2f)
                val r = size.minDimension * 0.46f
                val stroke = max(1.1f, 1.0.dp.toPx())
                for (i in 0 until 6) {
                    val a = (i * 60.0) * PI / 180.0
                    val dx = cos(a).toFloat()
                    val dy = sin(a).toFloat()
                    drawLine(tint, c, Offset(c.x + dx * r, c.y + dy * r), strokeWidth = stroke, cap = StrokeCap.Round)
                    val bx = c.x + dx * r * 0.58f
                    val by = c.y + dy * r * 0.58f
                    val bl = r * 0.34f
                    for (side in listOf(-1f, 1f)) {
                        val ba = a + side * (45.0 * PI / 180.0)
                        drawLine(tint, Offset(bx, by), Offset(bx + cos(ba).toFloat() * bl, by + sin(ba).toFloat() * bl), strokeWidth = stroke * 0.8f, cap = StrokeCap.Round)
                    }
                }
            }
            Text(
                text = "Merry Christmas",
                color = tint,
                style = plain(11, FontWeight.SemiBold).copy(lineHeight = 13.sp),
                maxLines = 1,
                softWrap = false,
            )
        }
    } else {
        val bg = accent.copy(alpha = if (dark) 0.18f else 0.10f)
        Box(
            modifier
                .background(bg, RectangleShape)
                .border(1.dp, accent.copy(alpha = if (dark) 0.65f else 0.55f), RectangleShape)
                .padding(horizontal = 6.dp, vertical = 2.dp)
                .clearAndSetSemantics { },
            contentAlignment = Alignment.Center,
        ) {
            Text(
                text = "* XMAS *",
                color = accent,
                style = mono(10, FontWeight.SemiBold).copy(lineHeight = 12.sp),
                maxLines = 1,
                softWrap = false,
            )
        }
    }
}

/** Subtle seasonal top cap on compose box (Christmas Classic snowdrift; New Year Classic & Pixel champagne gold hairline). */
@Composable
fun ChristmasSnowdriftCap(modifier: Modifier = Modifier, cornerRadius: Dp = 20.dp) {
    if (Theme.isNewYear) {
        NewYearGoldCap(modifier, cornerRadius = cornerRadius)
        return
    }
    if (!Theme.isChristmas || !LocalLook.current.isClassic) return
    val dark = Theme.isDark
    Canvas(modifier.fillMaxWidth().height(7.dp).clearAndSetSemantics { }) {
        val inset = (cornerRadius.toPx() * 0.52f).coerceAtMost(size.width * 0.16f)
        val left = inset
        val right = size.width - inset
        val span = (right - left).coerceAtLeast(1f)
        val h = size.height
        val path = Path().apply {
            moveTo(left, 0.5f)
            lineTo(right, 0.5f)
            cubicTo(
                right - span * 0.08f, h * 0.92f,
                right - span * 0.24f, h * 0.35f,
                right - span * 0.38f, h * 0.78f,
            )
            cubicTo(
                right - span * 0.52f, h * 1.05f,
                left + span * 0.34f, h * 0.30f,
                left + span * 0.18f, h * 0.82f,
            )
            cubicTo(
                left + span * 0.08f, h * 0.95f,
                left + span * 0.02f, h * 0.50f,
                left, 0.5f,
            )
            close()
        }
        val fill = if (dark) Color(0xFFEEF6F2).copy(alpha = 0.22f) else Color.White.copy(alpha = 0.96f)
        drawPath(path, fill)
        if (!dark) {
            val rim = Path().apply {
                moveTo(left, 1f)
                cubicTo(
                    left + span * 0.02f, h * 0.50f,
                    left + span * 0.08f, h * 0.95f,
                    left + span * 0.18f, h * 0.82f,
                )
                cubicTo(
                    left + span * 0.34f, h * 0.30f,
                    right - span * 0.52f, h * 1.05f,
                    right - span * 0.38f, h * 0.78f,
                )
                cubicTo(
                    right - span * 0.24f, h * 0.35f,
                    right - span * 0.08f, h * 0.92f,
                    right, 1f,
                )
            }
            drawPath(rim, Color(0xFF8EB0D2).copy(alpha = 0.48f), style = Stroke(width = 0.85.dp.toPx(), cap = StrokeCap.Round))
        }
    }
}

// 12×8 crisp pixel Santa hat grid (mirrors Mac specification):
// R = #F03E4B (bright red), D = #B31926 (crimson shade), W = #FAF8F2 (fur & pom-pom), S = #DBD5C7 (fur shade).
// Left-drooping pom-pom (cols 0..1) keeps the top-right `↺` rewind badge 100% clear!
private val pixelSantaHatGrid = arrayOf(
    ".....RRRR...",
    "...RRRRRRD..",
    "..RRRRRRRRD.",
    ".WRRRRRRRRD.",
    "WW.RRRRRRRD.",
    ".S..RRRRRRD.",
    "..WWWWWWWWWW",
    "..WSSSSSSSSS",
)

private val pixelHatRed = Color(0xFFF03E4B)
private val pixelHatShade = Color(0xFFB31926)
private val pixelHatFur = Color(0xFFFAF8F2)
private val pixelHatFurShade = Color(0xFFDBD5C7)

/**
 * Santa hat overlay for EVERY room member avatar (`RoomAvatarView`), hidden automatically when `side < 18.dp`.
 * - Classic: custom vector crimson gradient cone + highlight + fluffy scalloped white brim + left-drooping pom-pom.
 * - Pixel: exact `12×8` pixel Santa hat anchored along the square avatar's top edge (never obscuring `YOU`).
 * Always keeps the top-right `↺` rewind badge 100% unobstructed and sets `clip = false` so the peak is never cut.
 */
@Composable
fun SantaHatOverlay(side: Dp, classic: Boolean, modifier: Modifier = Modifier) {
    if (side < 18.dp) return
    if (Theme.isNewYear) {
        NewYearStarOrnament(side = side, classic = classic, modifier = modifier)
        return
    }
    if (!Theme.isChristmas) return
    val dark = Theme.isDark
    if (classic) {
        val hatW = side * 1.12f
        val hatH = side * 0.68f
        Canvas(
            modifier
                .graphicsLayer { clip = false }
                .offset(x = -side * 0.14f, y = -side * 0.38f)
                .size(hatW, hatH)
                .clearAndSetSemantics { },
        ) {
            val w = size.width
            val h = size.height
            // Soft contact shadow directly under the brim so white fur reads crisply on bright Light avatars.
            drawOval(
                color = Color.Black.copy(alpha = if (dark) 0.34f else 0.16f),
                topLeft = Offset(w * 0.20f, h * 0.68f),
                size = Size(w * 0.74f, h * 0.22f),
            )
            // Crimson curved cone sweeping softly toward the left pom-pom.
            val cone = Path().apply {
                moveTo(w * 0.23f, h * 0.72f)
                cubicTo(w * 0.26f, h * 0.32f, w * 0.42f, h * 0.08f, w * 0.60f, h * 0.10f)
                cubicTo(w * 0.78f, h * 0.12f, w * 0.88f, h * 0.42f, w * 0.90f, h * 0.70f)
                close()
            }
            val tail = Path().apply {
                moveTo(w * 0.56f, h * 0.10f)
                cubicTo(w * 0.36f, h * 0.06f, w * 0.17f, h * 0.22f, w * 0.14f, h * 0.47f)
                cubicTo(w * 0.21f, h * 0.50f, w * 0.29f, h * 0.43f, w * 0.34f, h * 0.34f)
                cubicTo(w * 0.40f, h * 0.24f, w * 0.48f, h * 0.20f, w * 0.58f, h * 0.22f)
                close()
            }
            val redBrush = Brush.linearGradient(
                colors = listOf(Color(0xFFF0404D), Color(0xFFD62230), Color(0xFFA91420)),
                start = Offset(w * 0.30f, h * 0.10f),
                end = Offset(w * 0.90f, h * 0.74f),
            )
            drawPath(tail, Color(0xFFC21A27))
            drawPath(cone, redBrush)
            // Subtle warm specular highlight along upper curve.
            val gloss = Path().apply {
                moveTo(w * 0.46f, h * 0.20f)
                quadraticTo(w * 0.66f, h * 0.18f, w * 0.76f, h * 0.48f)
            }
            drawPath(
                gloss,
                Color.White.copy(alpha = 0.24f),
                style = Stroke(width = max(1f, w * 0.045f), cap = StrokeCap.Round, join = StrokeJoin.Round),
            )
            // Fluffy white fur brim with gentle contour stroke for Light-mode legibility.
            val brimRect = Offset(w * 0.18f, h * 0.62f)
            val brimSize = Size(w * 0.77f, h * 0.24f)
            val brimOutline = if (dark) Color(0xFFCFD8D2).copy(alpha = 0.45f) else Color(0xFFB4C5D6).copy(alpha = 0.85f)
            drawRoundRect(
                color = Color(0xFFFDFEFE),
                topLeft = brimRect,
                size = brimSize,
                cornerRadius = CornerRadius(brimSize.height * 0.5f, brimSize.height * 0.5f),
            )
            // Extra soft scallops on the brim for plush feel.
            val puffR = brimSize.height * 0.52f
            drawCircle(Color(0xFFFDFEFE), puffR, Offset(w * 0.28f, h * 0.72f))
            drawCircle(Color(0xFFFDFEFE), puffR * 1.04f, Offset(w * 0.56f, h * 0.70f))
            drawCircle(Color(0xFFFDFEFE), puffR, Offset(w * 0.84f, h * 0.72f))
            drawRoundRect(
                color = brimOutline,
                topLeft = brimRect,
                size = brimSize,
                cornerRadius = CornerRadius(brimSize.height * 0.5f, brimSize.height * 0.5f),
                style = Stroke(width = max(0.8f, 0.7.dp.toPx())),
            )
            // Left-drooping fluffy white pom-pom.
            val pomR = w * 0.115f
            val pomCenter = Offset(w * 0.12f, h * 0.50f)
            drawCircle(Color.Black.copy(alpha = if (dark) 0.28f else 0.12f), pomR, pomCenter + Offset(0f, 0.8.dp.toPx()))
            drawCircle(Color(0xFFFDFEFE), pomR, pomCenter)
            drawCircle(brimOutline, pomR, pomCenter, style = Stroke(width = max(0.8f, 0.7.dp.toPx())))
        }
    } else {
        // Align the 10-col brim (cols 2..11) flush atop the square avatar's top border; pom-pom overhangs left 2 cols!
        val cellDp = side / 10f
        val hatW = cellDp * 12f
        val hatH = cellDp * 8f
        Canvas(
            modifier
                .graphicsLayer { clip = false }
                .offset(x = -cellDp * 2f, y = -cellDp * 5.8f)
                .size(hatW, hatH)
                .clearAndSetSemantics { },
        ) {
            val cellW = size.width / 12f
            val cellH = size.height / 8f
            val furFill = if (dark) pixelHatFur else Color(0xFFFFFFFF)
            val furRim = if (dark) pixelHatFurShade else Color(0xFFA9BCD0)
            // Subtle crisp contour behind white fur/pom-pom in Light mode so white never blends into snow paper.
            if (!dark) {
                val outline = Color(0xFF91A7BF).copy(alpha = 0.72f)
                val pad = max(1f, 0.75.dp.toPx())
                // Brim outline
                drawRect(
                    outline,
                    topLeft = Offset(2f * cellW - pad, 6f * cellH - pad),
                    size = Size(10f * cellW + pad * 2f, 2f * cellH + pad * 2f),
                )
                // Left pom-pom outline
                drawRect(
                    outline,
                    topLeft = Offset(-pad, 3f * cellH - pad),
                    size = Size(2f * cellW + pad * 2f, 3f * cellH + pad * 2f),
                )
            }
            for (y in pixelSantaHatGrid.indices) {
                val row = pixelSantaHatGrid[y]
                for (x in row.indices) {
                    val color = when (row[x]) {
                        'R' -> pixelHatRed
                        'D' -> pixelHatShade
                        'W' -> furFill
                        'S' -> furRim
                        else -> continue
                    }
                    // Slight 0.35px overlap avoids hairline seams between fractional scaled cells.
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
