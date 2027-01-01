package com.agentswitch.android.terminals

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.Orientation
import androidx.compose.foundation.gestures.draggable
import androidx.compose.foundation.gestures.rememberDraggableState
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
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
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.RectangleShape
import androidx.compose.ui.graphics.StrokeCap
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
import com.agentswitch.android.LocalNav
import com.agentswitch.android.demo.DemoData
import com.agentswitch.android.design.BrailleSpinner
import com.agentswitch.android.design.HairRule
import com.agentswitch.android.design.LocalLook
import com.agentswitch.android.design.PixelIconView
import com.agentswitch.android.design.Theme
import com.agentswitch.android.design.code
import com.agentswitch.android.design.lookWord
import com.agentswitch.android.design.mono
import com.agentswitch.android.design.plain
import com.agentswitch.android.design.rememberBeat
import com.agentswitch.kit.api.RecordItem
import com.agentswitch.kit.api.RecordStep
import com.agentswitch.kit.api.SubagentDisplay
import com.agentswitch.kit.api.SubagentRecord
import com.agentswitch.kit.api.SubagentSheetScope
import com.agentswitch.kit.api.SubagentSummary
import com.agentswitch.kit.api.subagentRecord
import com.agentswitch.kit.api.subagentStep
import com.agentswitch.kit.design.PixelIcon
import com.agentswitch.kit.feed.MessageDisplay
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlin.math.roundToInt

/**
 * Quiet in-stream sub-agent entry list (`1.5dp` neutral left vertical rail, soft status dot, zero outer box or
 * colored pill; aligned with Mac & iOS approved Simple View shots).
 */
@Composable
fun SubagentInlineList(
    subagents: List<SubagentSummary>,
    onOpen: (String) -> Unit,
    modifier: Modifier = Modifier,
) {
    if (subagents.isEmpty()) return
    val hasRunning = subagents.any { it.isRunning }
    val tick = if (hasRunning) rememberBeat(1000) else 0L
    val now = remember(tick) { System.currentTimeMillis() }
    Column(modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        for (sub in subagents) {
            SubagentInlineRow(subagent = sub, now = now, onClick = { onOpen(sub.id) })
        }
    }
}

@Composable
private fun SubagentInlineRow(subagent: SubagentSummary, now: Long, onClick: () -> Unit) {
    val classic = LocalLook.current.isClassic
    val railColor = Theme.line
    val stats = SubagentDisplay.compactStats(subagent, now)
    val detail = subagent.detailLine
    Column(
        Modifier.fillMaxWidth()
            .clickable(remember { MutableInteractionSource() }, null, role = Role.Button, onClickLabel = "Open ${subagent.displayName}", onClick = onClick)
            .drawBehind {
                drawRect(color = railColor, topLeft = Offset.Zero, size = Size(1.5.dp.toPx(), size.height))
            }
            .padding(start = 12.dp, top = 2.dp, bottom = 2.dp),
        verticalArrangement = Arrangement.spacedBy(3.dp),
    ) {
        Row(
            Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Row(
                Modifier.weight(1f),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                SubagentStatusDot(subagent.status, classic)
                Text(
                    androidx.compose.ui.text.buildAnnotatedString {
                        pushStyle(androidx.compose.ui.text.SpanStyle(color = Theme.ink, fontWeight = FontWeight.SemiBold))
                        append(subagent.displayName)
                        pop()
                        subagent.subtitle?.let { sub ->
                            pushStyle(androidx.compose.ui.text.SpanStyle(color = Theme.inkDim, fontWeight = FontWeight.Normal))
                            append(" · ")
                            pop()
                            pushStyle(androidx.compose.ui.text.SpanStyle(color = Theme.secondaryInk, fontWeight = FontWeight.Normal))
                            append(sub)
                            pop()
                        }
                    },
                    Modifier.weight(1f, fill = false),
                    color = Theme.ink,
                    style = if (classic) plain(14) else mono(13),
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                if (stats.isNotEmpty()) {
                    Text(
                        stats,
                        color = Theme.inkDim,
                        style = (if (classic) plain(12) else mono(11)).copy(fontFeatureSettings = "tnum"),
                        maxLines = 1,
                        softWrap = false,
                    )
                }
                if (classic) SubagentChevronRight(Theme.inkDim) else Text(">", color = Theme.inkDim, style = mono(11))
            }
        }
        if (!detail.isNullOrBlank()) {
            Text(
                MessageDisplay.readable(detail),
                Modifier.padding(start = 12.dp),
                color = Theme.secondaryInk,
                style = if (classic) plain(13) else mono(12),
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
            )
        }
    }
}

/** Request to open Option A sheet on [id] with either [SubagentSheetScope.Running] or [SubagentSheetScope.Turn]. */
data class SubagentOpenRequest(
    val id: String,
    val scope: SubagentSheetScope,
)

/**
 * Option A Bottom Sheet for inspecting sub-agent transcripts:
 * - Scoped borderless horizontal sibling tab bar (`Running` pinned + live, or `Turn` same-item + same `batchId`)
 * - Nested `parentId` breadcrumb for 1-tap return to parent level
 * - Quiet `1.5dp` left-rail `Task` prompt block + reused Simple View `RecordItemRow` transcript
 * - Quiet borderless dim hint on 404 (`Update Mac to v1.6.0+ to inspect subagent details`, #5968)
 * - Live 3s polling while running + bottom live activity line
 * - Instant dismiss via `×`, tap scrim, swipe-down drag handle, or system Back
 */
@Composable
fun SubagentSheetOverlay(
    harness: String,
    sessionId: String,
    initialId: String,
    scope: SubagentSheetScope,
    subagents: List<SubagentSummary>,
    onRefreshSubagents: suspend () -> Unit,
    onDismiss: () -> Unit,
    demoRecord: ((String) -> SubagentRecord?)? = null,
) {
    val model = LocalAppModel.current
    val nav = LocalNav.current
    val coroutineScope = rememberCoroutineScope()
    val classic = LocalLook.current.isClassic
    val density = LocalDensity.current

    var activeId by remember(initialId) { mutableStateOf(initialId) }
    val records = remember(harness, sessionId) { mutableStateMapOf<String, SubagentRecord>() }
    val pageEpochs = remember(harness, sessionId) { mutableStateMapOf<String, Long>() }
    val activeEarlierReqIds = remember(harness, sessionId) { mutableStateMapOf<String, Long>() }
    val earlierReqCounter = remember(harness, sessionId) { java.util.concurrent.atomic.AtomicLong(0L) }
    var loading by remember(activeId) { mutableStateOf(records[activeId] == null) }
    var loadingEarlier by remember(activeId) { mutableStateOf(false) }
    var error by remember(activeId) { mutableStateOf<String?>(null) }
    var unavailable404 by remember(activeId) { mutableStateOf(false) }
    var dragOffsetPx by remember { mutableFloatStateOf(0f) }

    var seenRunningIds by remember(scope) {
        mutableStateOf(if (scope is SubagentSheetScope.Running) scope.pinnedIds.toSet() else emptySet())
    }
    LaunchedEffect(subagents, scope) {
        if (scope is SubagentSheetScope.Running) {
            val newlyRunning = subagents.filter { it.isRunning }.map { it.id }
            if (newlyRunning.any { it !in seenRunningIds }) {
                seenRunningIds = seenRunningIds + newlyRunning
            }
        }
    }
    val effectiveScope = remember(scope, seenRunningIds) {
        if (scope is SubagentSheetScope.Running) SubagentSheetScope.Running(seenRunningIds.toList()) else scope
    }

    val listedCurrent = subagents.firstOrNull { it.id == activeId } ?: subagents.firstOrNull()
    val loaded = records[activeId]
    val effectiveSub = loaded?.subagent ?: listedCurrent
    val siblings = remember(activeId, subagents, effectiveScope) {
        SubagentDisplay.scopedTabs(activeId, subagents, effectiveScope).ifEmpty { listOfNotNull(listedCurrent) }
    }
    val breadcrumb = remember(activeId, subagents) { SubagentDisplay.breadcrumbFor(activeId, subagents) }
    val nestedChildren = remember(activeId, subagents) { SubagentDisplay.childrenOf(activeId, subagents) }

    val anyRunning = effectiveSub?.isRunning == true || siblings.any { it.isRunning }
    val tick = if (anyRunning) rememberBeat(1000) else 0L
    val now = remember(tick) { System.currentTimeMillis() }

    BackHandler(onBack = onDismiss)

    LaunchedEffect(activeId, harness, sessionId) {
        val targetId = activeId
        error = null
        unavailable404 = false
        if (records[targetId] == null) loading = true
        suspend fun fetchOnce(): Boolean {
            val api = model.api
            if (api == null) {
                if (demoRecord != null) {
                    val demo = demoRecord.invoke(targetId)
                    if (demo != null) {
                        records[targetId] = demo
                        unavailable404 = false
                    } else if (records[targetId] == null) {
                        unavailable404 = true
                    }
                }
                loading = false
                return false
            }
            return try {
                val res = api.subagentRecord(harness, sessionId, targetId)
                if (res != null) {
                    val existing = records[targetId]
                    val (merged, replaced) = mergeSubagentRecordWithReplaced(existing, res)
                    records[targetId] = merged
                    if (replaced) {
                        pageEpochs[targetId] = (pageEpochs[targetId] ?: 0L) + 1L
                        activeEarlierReqIds[targetId] = 0L
                        if (targetId == activeId) loadingEarlier = false
                    }
                    error = null
                    unavailable404 = false
                    true
                } else {
                    if (records[targetId] == null) unavailable404 = true
                    false
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                if (records[targetId] == null) error = e.message ?: e.toString()
                true
            } finally {
                loading = false
            }
        }
        val canPoll = fetchOnce()
        while (canPoll && model.api != null && !unavailable404 && (records[targetId]?.subagent?.isRunning == true || subagents.any { it.isRunning })) {
            delay(3_000)
            try {
                onRefreshSubagents()
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
            }
            if (!fetchOnce()) break
        }
    }

    fun loadEarlier() {
        val api = model.api ?: return
        val targetId = activeId
        val current = records[targetId] ?: return
        if (!current.record.more || loadingEarlier) return
        val before = current.record.cursor
        val epoch = pageEpochs[targetId] ?: 0L
        val reqId = earlierReqCounter.incrementAndGet()
        activeEarlierReqIds[targetId] = reqId
        loadingEarlier = true
        coroutineScope.launch {
            try {
                val earlier = api.subagentRecord(harness, sessionId, targetId, limit = 80, before = before)
                if (earlier != null) {
                    val latest = records[targetId]
                    if (latest != null &&
                        (pageEpochs[targetId] ?: 0L) == epoch &&
                        latest.record.cursor == before &&
                        activeEarlierReqIds[targetId] == reqId
                    ) {
                        val known = latest.record.items.mapTo(HashSet()) { it.id }
                        val mergedItems = earlier.record.items.filter { it.id !in known } + latest.record.items
                        records[targetId] = latest.copy(
                            subagent = earlier.subagent ?: latest.subagent,
                            record = latest.record.copy(
                                items = mergedItems,
                                cursor = earlier.record.cursor,
                                more = earlier.record.more,
                            ),
                        )
                    }
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                if (targetId == activeId &&
                    (pageEpochs[targetId] ?: 0L) == epoch &&
                    records[targetId]?.record?.cursor == before &&
                    activeEarlierReqIds[targetId] == reqId
                ) {
                    error = e.message ?: e.toString()
                }
            } finally {
                if ((pageEpochs[targetId] ?: 0L) == epoch && activeEarlierReqIds[targetId] == reqId) {
                    activeEarlierReqIds[targetId] = 0L
                    if (targetId == activeId) loadingEarlier = false
                }
            }
        }
    }

    val dismissThresholdPx = with(density) { 96.dp.toPx() }
    val dragState = rememberDraggableState { delta ->
        dragOffsetPx = (dragOffsetPx + delta).coerceAtLeast(0f)
    }

    val sheetShape = if (classic) RoundedCornerShape(topStart = 20.dp, topEnd = 20.dp) else RectangleShape
    val sheetGround = if (classic) Theme.panel else Theme.base
    val scrimAlpha = if (Theme.isDark) 0.56f else 0.28f

    Box(Modifier.fillMaxSize()) {
        // Dimmed backdrop scrim: tap anywhere above the sheet to dismiss instantly.
        Box(
            Modifier.fillMaxSize()
                .background(Color.Black.copy(alpha = scrimAlpha))
                .clickable(remember { MutableInteractionSource() }, null, onClick = onDismiss),
        )
        Column(
            Modifier.align(Alignment.BottomCenter)
                .fillMaxWidth()
                .fillMaxHeight(0.91f)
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
            // Draggable header region (drag handle + optional nested breadcrumb + borderless sibling tabs + ×).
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
                if (breadcrumb.size > 1) {
                    Row(
                        Modifier.fillMaxWidth()
                            .horizontalScroll(rememberScrollState())
                            .padding(horizontal = Theme.Space.l)
                            .padding(top = 6.dp, bottom = 2.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(5.dp),
                    ) {
                        breadcrumb.forEachIndexed { idx, crumb ->
                            val isCurrent = idx == breadcrumb.lastIndex
                            if (idx > 0) Text("›", color = Theme.inkDim, style = if (classic) plain(12) else mono(11))
                            Text(
                                crumb.displayName,
                                Modifier.then(
                                    if (!isCurrent) Modifier.clickable(remember { MutableInteractionSource() }, null, role = Role.Button) {
                                        activeId = crumb.id
                                    } else Modifier,
                                ),
                                color = if (isCurrent) Theme.ink else Theme.secondaryInk,
                                style = if (classic) plain(12, if (isCurrent) FontWeight.Medium else FontWeight.Normal) else mono(11, if (isCurrent) FontWeight.SemiBold else FontWeight.Normal),
                                maxLines = 1,
                            )
                        }
                    }
                }
                Row(
                    Modifier.fillMaxWidth().padding(start = Theme.Space.l, end = 8.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    val tabScroll = rememberScrollState()
                    Row(
                        Modifier.weight(1f).horizontalScroll(tabScroll),
                        horizontalArrangement = Arrangement.spacedBy(18.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        for (sibling in siblings) {
                            val selected = sibling.id == activeId
                            val underlineColor = Theme.ink
                            Row(
                                Modifier.clickable(remember { MutableInteractionSource() }, null, role = Role.Button) {
                                    activeId = sibling.id
                                }.drawBehind {
                                    if (selected) {
                                        val h = (if (classic) 1.5.dp else 2.dp).toPx()
                                        drawRect(underlineColor, Offset(0f, size.height - h), Size(size.width, h))
                                    }
                                }.padding(vertical = 10.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(6.dp),
                            ) {
                                SubagentStatusDot(sibling.status, classic)
                                Text(
                                    sibling.displayName,
                                    color = if (selected) Theme.ink else Theme.secondaryInk,
                                    style = if (classic) plain(14, if (selected) FontWeight.SemiBold else FontWeight.Normal)
                                    else mono(13, if (selected) FontWeight.SemiBold else FontWeight.Normal),
                                    maxLines = 1,
                                    softWrap = false,
                                )
                            }
                        }
                    }
                    Box(
                        Modifier.size(36.dp)
                            .clickable(remember { MutableInteractionSource() }, null, role = Role.Button, onClickLabel = "Close", onClick = onDismiss)
                            .semantics { contentDescription = "Close subagent viewer" },
                        contentAlignment = Alignment.Center,
                    ) {
                        SubagentCloseGlyph(Theme.ink)
                    }
                }
                HairRule()
            }

            // Sub-agent transcript body.
            val items = loaded?.record?.items ?: emptyList()
            val taskPromptItem = items.firstOrNull()?.takeIf { it.kind == RecordItem.Kind.User && it.text.isNotBlank() }
            val bodyItems = if (taskPromptItem != null) items.drop(1) else items
            val matchedChildIds = remember(bodyItems, nestedChildren) {
                val matched = HashSet<String>()
                for (item in bodyItems) {
                    if (item.kind != RecordItem.Kind.Work) continue
                    for (step in item.steps) {
                        if (step.kind == RecordStep.Kind.Agent) {
                            SubagentDisplay.matchStep(step, nestedChildren)?.let { matched.add(it.id) }
                        }
                    }
                }
                matched
            }
            val unmatchedChildren = remember(nestedChildren, matchedChildIds) {
                nestedChildren.filter { it.id !in matchedChildIds }
            }
            val canShowChanges = harness == "claude-code" || harness == "codex"
            val stepLoader: suspend (String, Int) -> com.agentswitch.kit.api.RecordStepDetail? = remember(model.api, harness, sessionId, activeId) {
                { work, index ->
                    val api = model.api
                    if (api == null) {
                        if (BuildConfig.DEBUG) DemoData.stepDetail else null
                    } else {
                        api.subagentStep(harness, sessionId, activeId, work, index)
                    }
                }
            }

            CompositionLocalProvider(LocalStepLoader provides stepLoader) {
                LazyColumn(
                    Modifier.weight(1f).fillMaxWidth(),
                    contentPadding = PaddingValues(horizontal = Theme.Space.l, vertical = Theme.Space.m),
                    verticalArrangement = Arrangement.spacedBy(Theme.Space.m),
                ) {
                    effectiveSub?.let { sub ->
                        item(key = "meta-${sub.id}") {
                            SubagentMetaHeader(subagent = sub, harness = harness, now = now)
                        }
                    }
                    if (loaded?.record?.more == true) {
                        item(key = "earlier") {
                            Row(
                                Modifier.fillMaxWidth()
                                    .clickable(remember { MutableInteractionSource() }, null, enabled = !loadingEarlier, role = Role.Button) { loadEarlier() }
                                    .padding(vertical = 4.dp),
                                horizontalArrangement = Arrangement.spacedBy(6.dp, Alignment.CenterHorizontally),
                                verticalAlignment = Alignment.CenterVertically,
                            ) {
                                if (loadingEarlier) BrailleSpinner(color = Theme.secondaryInk)
                                Text(lookWord("Earlier"), color = Theme.signal, style = mono(13, FontWeight.Medium))
                            }
                        }
                    }
                    if (taskPromptItem != null) {
                        item(key = "task-${taskPromptItem.id}") {
                            SubagentTaskBlock(taskPromptItem.text)
                        }
                    }
                    error?.let { err ->
                        item(key = "error") {
                            Text(err, color = Theme.failed, style = plain(13))
                        }
                    }
                    if (loading && items.isEmpty()) {
                        item(key = "loading") {
                            Box(Modifier.fillMaxWidth().padding(vertical = Theme.Space.xl), contentAlignment = Alignment.Center) {
                                BrailleSpinner(color = Theme.secondaryInk)
                            }
                        }
                    } else if (unavailable404 && items.isEmpty() && error == null) {
                        item(key = "unavailable-404") {
                            Text(
                                "Update Mac to v1.6.0+ to inspect subagent details",
                                color = Theme.inkDim,
                                style = if (classic) plain(13) else mono(12),
                            )
                        }
                    } else if (!loading && items.isEmpty() && error == null && effectiveSub?.isRunning != true) {
                        item(key = "empty") {
                            Text("No transcript recorded yet.", color = Theme.inkDim, style = plain(13))
                        }
                    }
                    items(bodyItems, key = { it.id }) { item ->
                        RecordItemRow(
                            item = item,
                            running = effectiveSub?.isRunning == true && item.id == bodyItems.lastOrNull()?.id && item.kind == RecordItem.Kind.Work,
                            changes = if (canShowChanges) ({
                                nav.present("changes") { ChangesSheet(harness = harness, session = sessionId, work = item.id, subagentId = activeId) }
                            }) else null,
                            pictures = null,
                            isHistorical = true,
                            subagents = nestedChildren,
                            onOpenSubagent = { childId, _ -> activeId = childId },
                            defaultExpandWork = true,
                        )
                    }
                    if (unmatchedChildren.isNotEmpty()) {
                        item(key = "children-$activeId") {
                            SubagentInlineList(unmatchedChildren, onOpen = { childId -> activeId = childId })
                        }
                    }
                    if (effectiveSub?.isRunning == true) {
                        item(key = "live-${effectiveSub.id}") {
                            SubagentLiveActivityLine(effectiveSub, now)
                        }
                    }
                    item(key = "pad") { Spacer(Modifier.height(Theme.Space.s)) }
                }
            }
        }
    }
}

@Composable
private fun SubagentMetaHeader(subagent: SubagentSummary, harness: String, now: Long) {
    val classic = LocalLook.current.isClassic
    val meta = SubagentDisplay.metaLine(subagent, harness, now)
    val subtitle = subagent.subtitle
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
        Text(
            androidx.compose.ui.text.buildAnnotatedString {
                if (!subtitle.isNullOrBlank()) {
                    append(subtitle)
                    if (meta.isNotEmpty()) {
                        pushStyle(androidx.compose.ui.text.SpanStyle(color = Theme.inkDim, fontWeight = FontWeight.Normal))
                        append("  ·  ")
                        pop()
                    }
                }
                if (meta.isNotEmpty()) {
                    pushStyle(androidx.compose.ui.text.SpanStyle(color = Theme.secondaryInk, fontWeight = FontWeight.Normal))
                    append(meta)
                    pop()
                }
            },
            color = Theme.ink,
            style = (if (classic) plain(13, FontWeight.Medium) else mono(12, FontWeight.Medium)).copy(fontFeatureSettings = "tnum"),
            maxLines = 2,
            overflow = TextOverflow.Ellipsis,
        )
    }
}

/** Quiet left-rail task prompt block (zero card box, zero bubble; matches Mac & iOS Option A sheet). */
@Composable
private fun SubagentTaskBlock(text: String) {
    val classic = LocalLook.current.isClassic
    val railColor = Theme.line
    Column(
        Modifier.fillMaxWidth()
            .drawBehind {
                drawRect(railColor, Offset.Zero, Size(1.5.dp.toPx(), size.height))
            }
            .padding(start = 12.dp, top = 2.dp, bottom = 2.dp),
        verticalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        Text(
            lookWord("Task"),
            color = Theme.inkDim,
            style = if (classic) plain(12, FontWeight.Medium) else mono(11, FontWeight.Medium),
        )
        SelectionContainer {
            Text(
                MessageDisplay.readable(text),
                color = Theme.ink,
                style = plain(14),
            )
        }
    }
}

@Composable
private fun SubagentLiveActivityLine(subagent: SubagentSummary, now: Long) {
    val classic = LocalLook.current.isClassic
    val doing = subagent.detailLine ?: "Running"
    val elapsed = SubagentDisplay.formatDuration(subagent.durationSeconds(now))
    Row(
        Modifier.fillMaxWidth().padding(top = 4.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(7.dp),
    ) {
        SubagentStatusDot(SubagentSummary.Status.Running, classic)
        Text(
            MessageDisplay.readable(doing),
            Modifier.weight(1f, fill = false),
            color = Theme.secondaryInk,
            style = if (classic) code(12) else mono(12),
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
        )
        if (elapsed != null) {
            Text("·", color = Theme.inkDim, style = mono(12))
            Text(
                elapsed,
                color = Theme.inkDim,
                style = mono(12).copy(fontFeatureSettings = "tnum"),
                maxLines = 1,
                softWrap = false,
            )
        }
    }
}

@Composable
internal fun SubagentStatusDot(status: SubagentSummary.Status, classic: Boolean) {
    val tint = when (status) {
        SubagentSummary.Status.Running -> Theme.busy.copy(alpha = 0.85f)
        SubagentSummary.Status.Error -> Theme.failed.copy(alpha = 0.72f)
        else -> Theme.inkDim.copy(alpha = 0.55f)
    }
    if (classic) {
        Box(Modifier.size(6.dp).background(tint, CircleShape))
    } else {
        Box(Modifier.size(5.dp).background(tint))
    }
}

@Composable
private fun SubagentChevronRight(color: Color) {
    Canvas(Modifier.size(width = 6.dp, height = 10.dp)) {
        val w = 1.4.dp.toPx()
        drawLine(color, Offset(0f, 0f), Offset(size.width, size.height / 2), w, StrokeCap.Round)
        drawLine(color, Offset(size.width, size.height / 2), Offset(0f, size.height), w, StrokeCap.Round)
    }
}

@Composable
private fun SubagentCloseGlyph(color: Color) {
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

/** Keeps earlier pages already loaded while replacing the latest tail window cleanly; returns `(merged, replaced)`. */
internal fun mergeSubagentRecordWithReplaced(existing: SubagentRecord?, incoming: SubagentRecord): Pair<SubagentRecord, Boolean> {
    if (existing == null) return incoming to true
    val first = incoming.record.items.firstOrNull()?.offset
    val earliest = existing.record.items.firstOrNull()?.offset
    val last = existing.record.items.lastOrNull { it.offset != null }?.offset
    val sameHeadInPlace = first != null &&
        earliest == first &&
        existing.record.items.firstOrNull()?.id == incoming.record.items.firstOrNull()?.id &&
        existing.record.items.firstOrNull()?.at == incoming.record.items.firstOrNull()?.at &&
        existing.record.cursor == incoming.record.cursor &&
        existing.record.more == incoming.record.more
    if (sameHeadInPlace) {
        return incoming to false
    }
    if (first == null || earliest == null || earliest >= first || last == null || last < first) {
        return incoming to true
    }
    val mergedItems = existing.record.items.filter { (it.offset ?: Long.MAX_VALUE) < first } + incoming.record.items
    return incoming.copy(
        record = incoming.record.copy(
            items = mergedItems,
            cursor = existing.record.cursor,
            more = existing.record.more,
        ),
    ) to false
}
