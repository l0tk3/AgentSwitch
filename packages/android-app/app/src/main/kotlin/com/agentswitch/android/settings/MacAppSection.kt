package com.agentswitch.android.settings

import android.content.Intent
import android.net.Uri
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.Orientation
import androidx.compose.foundation.gestures.draggable
import androidx.compose.foundation.gestures.rememberDraggableState
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.offset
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
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.RectangleShape
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import com.agentswitch.android.BuildConfig
import com.agentswitch.android.LocalAppModel
import com.agentswitch.android.components.MarkdownView
import com.agentswitch.android.demo.DemoData
import com.agentswitch.android.demo.LocalDemo
import com.agentswitch.android.design.BrailleSpinner
import com.agentswitch.android.design.FormRow
import com.agentswitch.android.design.FormSection
import com.agentswitch.android.design.HairRule
import com.agentswitch.android.design.LocalLook
import com.agentswitch.android.design.PixelBox
import com.agentswitch.android.design.PixelBoxEffect
import com.agentswitch.android.design.PixelIconView
import com.agentswitch.android.design.Theme
import com.agentswitch.android.design.lookWord
import com.agentswitch.android.design.mono
import com.agentswitch.android.design.plain
import com.agentswitch.kit.api.AppUpdateInfo
import com.agentswitch.kit.api.ReleaseUpdateInfo
import com.agentswitch.kit.design.PixelIcon
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlin.math.roundToInt

/**
 * The Mac app, seen from the phone (assistant-v0 §5, #5920): GitHub Release update check + concise Changelog viewer
 * (borderless plain-text `Changelog` link -> Bottom Sheet) alongside any locally staged AgentSwitch.app build.
 */
@Composable
fun MacAppSection(onShowChangelog: (ReleaseUpdateInfo) -> Unit = {}) {
    val model = LocalAppModel.current
    val demo = LocalDemo.current
    val scope = rememberCoroutineScope()
    val classic = LocalLook.current.isClassic

    var update by remember { mutableStateOf<AppUpdateInfo?>(null) }
    var release by remember { mutableStateOf<ReleaseUpdateInfo?>(if (demo && BuildConfig.DEBUG) DemoData.releaseUpdate else null) }
    var checking by remember { mutableStateOf(false) }
    var actingRelease by remember { mutableStateOf(false) }
    var confirmingLocal by remember { mutableStateOf(false) }
    var confirmingRelease by remember { mutableStateOf<String?>(null) }
    var requestedLocal by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }

    LaunchedEffect(model.api, demo) {
        if (demo && BuildConfig.DEBUG) {
            release = DemoData.releaseUpdate
            return@LaunchedEffect
        }
        val api = model.api ?: return@LaunchedEffect
        update = try { api.appUpdate() } catch (e: CancellationException) { throw e } catch (_: Exception) { null }
        release = try { api.releaseUpdate() } catch (e: CancellationException) { throw e } catch (_: Exception) { null }
    }

    // Poll while downloading/verifying or installing a release so progress updates smoothly.
    val activePhase = release?.phase
    LaunchedEffect(model.api, activePhase) {
        val api = model.api ?: return@LaunchedEffect
        if (activePhase != "downloading" && activePhase != "installing") return@LaunchedEffect
        while (true) {
            delay(1_500)
            val next = try { api.releaseUpdate() } catch (e: CancellationException) { throw e } catch (_: Exception) { null }
            if (next != null) {
                release = next
                if (next.phase != "downloading" && next.phase != "installing") break
            }
        }
    }

    PixelBoxEffect(confirmingLocal, { confirmingLocal = false }) {
        PixelBox(
            head = "安装新版本？", tone = PixelBox.Tone.Amber, message = "正在进行的任务将中断",
            actions = listOf(PixelBox.Action("Install and Restart", PixelBox.Action.Role.Primary) {
                val api = model.api
                if (api != null) scope.launch {
                    try { api.installUpdate(); requestedLocal = true; error = null }
                    catch (e: CancellationException) { throw e }
                    catch (e: Exception) { error = e.message ?: e.javaClass.simpleName }
                }
            }),
        )
    }

    PixelBoxEffect(confirmingRelease, { confirmingRelease = null }) { version ->
        PixelBox(
            head = "Install v$version?", tone = PixelBox.Tone.Amber, message = "Running tasks on the Mac will be interrupted while AgentSwitch restarts.",
            actions = listOf(PixelBox.Action("Install and Restart", PixelBox.Action.Role.Primary) {
                val api = model.api
                if (api != null) scope.launch {
                    actingRelease = true
                    try {
                        release = api.installReleaseUpdate(version)
                        error = null
                    } catch (e: CancellationException) {
                        throw e
                    } catch (e: Exception) {
                        error = e.message ?: e.javaClass.simpleName
                    } finally {
                        actingRelease = false
                    }
                }
            }),
        )
    }

    val rel = release
    if (rel != null) {
        FormSection("Mac App") {
            FormRow(first = true) {
                Text("Version", Modifier.weight(1f), color = Theme.ink, style = plain(16))
                Text(rel.current.takeIf { it.isNotBlank() }?.let { "v$it" } ?: (update?.running ?: "—"), color = Theme.secondaryInk, style = mono(13))
            }
            val avail = rel.available
            if (avail != null) {
                FormRow {
                    Text("Available", Modifier.weight(1f), color = Theme.ink, style = plain(16))
                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        Text("v$avail", color = Theme.ink, style = mono(13, FontWeight.Medium))
                        if (rel.hasChangelog) {
                            Text("·", color = Theme.inkDim, style = mono(12))
                            Text(
                                lookWord("Changelog"),
                                Modifier.clickable(remember { MutableInteractionSource() }, null, role = Role.Button, onClickLabel = "View changelog") {
                                    onShowChangelog(rel)
                                }.padding(vertical = 4.dp),
                                color = Theme.signal,
                                style = if (classic) plain(14, FontWeight.Medium) else mono(13, FontWeight.Medium),
                                maxLines = 1,
                            )
                        }
                    }
                }
                when {
                    rel.phase == "downloading" -> {
                        val progress = rel.progress
                        val status = when {
                            progress?.isVerifying == true -> "Verifying v$avail…"
                            progress?.percent != null -> "Downloading v$avail · ${progress.percent}%"
                            else -> "Downloading v$avail…"
                        }
                        FormRow {
                            Text(status, Modifier.weight(1f), color = Theme.secondaryInk, style = plain(15))
                            BrailleSpinner(color = Theme.secondaryInk)
                        }
                    }
                    rel.phase == "installing" -> {
                        FormRow {
                            Text("Installing v$avail…", Modifier.weight(1f), color = Theme.secondaryInk, style = plain(15))
                            BrailleSpinner(color = Theme.secondaryInk)
                        }
                    }
                    rel.phase == "ready" && rel.staged == avail -> {
                        FormRow(onClick = if (actingRelease) null else ({ confirmingRelease = avail })) {
                            Text("Install v$avail", Modifier.weight(1f), color = Theme.signal, style = if (classic) plain(16, FontWeight.Medium) else mono(14, FontWeight.Medium))
                            if (actingRelease) BrailleSpinner(color = Theme.secondaryInk)
                        }
                    }
                    rel.supported -> {
                        FormRow(onClick = if (actingRelease || model.api == null) null else ({
                            val api = model.api
                            if (api != null) scope.launch {
                                actingRelease = true
                                try {
                                    release = api.prepareReleaseUpdate(avail)
                                    error = null
                                } catch (e: CancellationException) {
                                    throw e
                                } catch (e: Exception) {
                                    error = e.message ?: e.javaClass.simpleName
                                } finally {
                                    actingRelease = false
                                }
                            }
                        })) {
                            Text("Download v$avail", Modifier.weight(1f), color = Theme.signal, style = if (classic) plain(16, FontWeight.Medium) else mono(14, FontWeight.Medium))
                            if (actingRelease) BrailleSpinner(color = Theme.secondaryInk)
                        }
                    }
                    else -> {
                        val reason = rel.reason
                        if (!reason.isNullOrBlank()) NoteRow(reason)
                    }
                }
            }
            if (rel.phase != "downloading" && rel.phase != "installing") {
                FormRow(onClick = if (checking || model.api == null) null else ({
                    val api = model.api
                    if (api != null) scope.launch {
                        checking = true
                        try {
                            release = api.checkReleaseUpdate()
                            error = null
                        } catch (e: CancellationException) {
                            throw e
                        } catch (e: Exception) {
                            error = e.message ?: e.javaClass.simpleName
                        } finally {
                            checking = false
                        }
                    }
                })) {
                    Text("Check for Updates", Modifier.weight(1f), color = Theme.ink, style = plain(16))
                    when {
                        checking -> BrailleSpinner(color = Theme.secondaryInk)
                        rel.phase == "checked" && rel.available == null -> Text("Up to date", color = Theme.secondaryInk, style = mono(12))
                    }
                }
            }
            rel.last?.takeIf { !it.ok }?.let { last ->
                val why = last.error ?: "unknown error"
                NoteRow(if (last.reverted) "Last update reverted (v${last.version}): $why" else "Last update failed (v${last.version}): $why", color = Theme.waiting)
            }
            rel.error?.let { NoteRow(it, color = Theme.failed) }
            error?.let { NoteRow(it, color = Theme.failed) }
        }
    }

    val stagedLocal = update?.staged
    if (rel == null || stagedLocal != null || requestedLocal || update?.last?.ok == false) {
        FormSection(if (rel == null) "Mac App" else "Local Build") {
            if (stagedLocal != null && !requestedLocal) {
                FormRow(first = true, onClick = { confirmingLocal = true }) {
                    Text("Install New Version", Modifier.weight(1f), color = Theme.ink, style = plain(16))
                    Text(stagedLocal, color = Theme.secondaryInk, style = mono(13))
                }
            } else if (requestedLocal) {
                NoteRow("正在安装，Mac 上的 AgentSwitch 将重启，结果将显示在对话中", first = true)
            } else if (rel == null) {
                FormRow(first = true) {
                    Text("Version", Modifier.weight(1f), color = Theme.ink, style = plain(16))
                    Text(update?.running ?: "—", color = Theme.secondaryInk, style = mono(13))
                }
            }
            update?.last?.takeIf { !it.ok }?.let {
                NoteRow(
                    if (it.reverted) "上次更新失败，已恢复至上一版本：${it.reason}" else "上次更新未安装：${it.reason}",
                    first = rel != null && stagedLocal == null && !requestedLocal,
                    color = Theme.waiting,
                )
            }
            if (rel == null) error?.let { NoteRow(it, color = Theme.failed) }
        }
    }
}

/**
 * Restrained borderless Bottom Sheet showing concise GitHub Release notes (`#5920`), with plain-text `View on GitHub`
 * footer link when `releaseUrl` is provided. Supports drag-down, scrim tap, system Back, and `×` close.
 */
@Composable
internal fun ReleaseChangelogSheet(release: ReleaseUpdateInfo, onDismiss: () -> Unit) {
    val classic = LocalLook.current.isClassic
    val context = LocalContext.current
    val density = LocalDensity.current
    var dragOffsetPx by remember { mutableFloatStateOf(0f) }
    val dismissThresholdPx = with(density) { 96.dp.toPx() }
    val dragState = rememberDraggableState { delta ->
        dragOffsetPx = (dragOffsetPx + delta).coerceAtLeast(0f)
    }

    BackHandler(onBack = onDismiss)

    val versionLabel = release.available?.let { "v$it" } ?: "New Version"
    val sheetShape = if (classic) RoundedCornerShape(topStart = 20.dp, topEnd = 20.dp) else RectangleShape
    val sheetGround = if (classic) Theme.panel else Theme.base
    val scrimAlpha = if (Theme.isDark) 0.56f else 0.28f

    Box(Modifier.fillMaxSize()) {
        Box(
            Modifier.fillMaxSize()
                .background(Color.Black.copy(alpha = scrimAlpha))
                .clickable(remember { MutableInteractionSource() }, null, onClick = onDismiss),
        )
        Column(
            Modifier.align(Alignment.BottomCenter)
                .fillMaxWidth()
                .fillMaxHeight(0.76f)
                .offset { IntOffset(0, dragOffsetPx.roundToInt()) }
                .then(
                    if (classic) {
                        Modifier.shadow(elevation = 16.dp, shape = sheetShape)
                            .clip(sheetShape)
                            .background(sheetGround, sheetShape)
                    } else {
                        Modifier.background(sheetGround, RectangleShape)
                            .border(1.dp, Theme.ink, RectangleShape)
                    },
                )
                .clickable(remember { MutableInteractionSource() }, null) {}
                .navigationBarsPadding(),
        ) {
            Column(
                Modifier.fillMaxWidth().draggable(
                    state = dragState,
                    orientation = Orientation.Vertical,
                    onDragStopped = { velocity ->
                        if (dragOffsetPx > dismissThresholdPx || velocity > 1200f) onDismiss()
                        else dragOffsetPx = 0f
                    },
                ),
            ) {
                if (classic) {
                    Box(Modifier.fillMaxWidth().padding(top = 8.dp, bottom = 2.dp), contentAlignment = Alignment.Center) {
                        Box(Modifier.size(width = 36.dp, height = 4.dp).background(Theme.inkDim.copy(alpha = 0.35f), CircleShape))
                    }
                }
                Row(
                    Modifier.fillMaxWidth().padding(start = Theme.Space.l, end = 8.dp, top = 8.dp, bottom = 10.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                        Text(
                            "What's New in $versionLabel",
                            color = Theme.ink,
                            style = if (classic) plain(16, FontWeight.SemiBold) else mono(14, FontWeight.SemiBold),
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                        release.publishedDate?.let { date ->
                            Text(
                                "Released $date",
                                color = Theme.inkDim,
                                style = if (classic) plain(12) else mono(11),
                                maxLines = 1,
                            )
                        }
                    }
                    Box(
                        Modifier.size(36.dp)
                            .clickable(remember { MutableInteractionSource() }, null, role = Role.Button, onClickLabel = "Close", onClick = onDismiss)
                            .semantics { contentDescription = "Close changelog" },
                        contentAlignment = Alignment.Center,
                    ) {
                        ChangelogCloseGlyph(Theme.ink)
                    }
                }
                HairRule()
            }

            Column(
                Modifier.weight(1f)
                    .fillMaxWidth()
                    .verticalScroll(rememberScrollState())
                    .padding(horizontal = Theme.Space.l, vertical = Theme.Space.m),
            ) {
                val notes = release.notes
                if (!notes.isNullOrBlank()) {
                    SelectionContainer {
                        MarkdownView(notes, Modifier.fillMaxWidth())
                    }
                } else {
                    Text("No release notes included for this version.", color = Theme.inkDim, style = plain(14))
                }
                Spacer(Modifier.height(Theme.Space.s))
            }

            release.releaseUrl?.let { url ->
                HairRule()
                Box(
                    Modifier.fillMaxWidth().padding(horizontal = Theme.Space.l, vertical = 12.dp),
                    contentAlignment = Alignment.CenterStart,
                ) {
                    Text(
                        lookWord("View on GitHub"),
                        Modifier.clickable(remember { MutableInteractionSource() }, null, role = Role.Button, onClickLabel = "View on GitHub") {
                            try {
                                context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                            } catch (_: Exception) {
                            }
                        }.padding(vertical = 2.dp),
                        color = Theme.signal,
                        style = if (classic) plain(14, FontWeight.Medium) else mono(13, FontWeight.Medium),
                    )
                }
            }
        }
    }
}

@Composable
private fun ChangelogCloseGlyph(color: Color) {
    if (LocalLook.current.isClassic) {
        Canvas(Modifier.size(12.dp)) {
            val w = 1.7.dp.toPx()
            drawLine(color, Offset(0f, 0f), Offset(size.width, size.height), w, StrokeCap.Round)
            drawLine(color, Offset(size.width, 0f), Offset(0f, size.height), w, StrokeCap.Round)
        }
    } else {
        PixelIconView(PixelIcon.close, tier = PixelIcon.Tier.Micro, color = color)
    }
}
