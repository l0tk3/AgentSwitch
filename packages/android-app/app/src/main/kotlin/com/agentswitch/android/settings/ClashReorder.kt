package com.agentswitch.android.settings

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.gestures.detectVerticalDragGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.positionInParent
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.zIndex
import com.agentswitch.android.design.LocalLook
import com.agentswitch.android.design.Theme
import com.agentswitch.android.design.mono
import com.agentswitch.android.design.reduceMotion

/**
 * Pure, deterministic drag-to-reorder math for Clash service node priority lists (`#8597`).
 * Tested independently on JVM without Android instrumentation.
 */
internal object ClashNodeReorder {
    data class Slot(val topPx: Float, val heightPx: Float) {
        val centerPx: Float get() = topPx + heightPx * 0.5f
        val bottomPx: Float get() = topPx + heightPx
    }

    /** Move element at [fromIndex] to [toIndex], returning a new list (or the input if invalid/no-op). */
    fun moveItem(items: List<String>, fromIndex: Int, toIndex: Int): List<String> {
        if (fromIndex !in items.indices || toIndex !in items.indices || fromIndex == toIndex) return items
        return items.toMutableList().apply {
            val item = removeAt(fromIndex)
            add(toIndex, item)
        }
    }

    /**
     * Reconcile a user-dragged [desired] order against the latest authoritative [live] list when persisting:
     * - Preserves the dragged priority order for every node still in [live] (deduplicated).
     * - Never resurrects deleted nodes and preserves any concurrently added nodes at the tail.
     */
    fun reconcileOrder(live: List<String>, desired: List<String>): List<String> {
        if (live.size <= 1) return live
        val liveSet = live.toHashSet()
        val seen = LinkedHashSet<String>(live.size)
        val out = ArrayList<String>(live.size)
        for (node in desired) {
            if (node in liveSet && seen.add(node)) {
                out.add(node)
            }
        }
        for (node in live) {
            if (seen.add(node)) {
                out.add(node)
            }
        }
        return out
    }

    data class StepSwapResult(val index: Int, val offsetPx: Float, val slots: List<Slot>)

    /**
     * Advance a live vertical drag by comparing the dragged row's center against its neighbor in [dragDirection]
     * (`-1` moving up, `+1` moving down, `0` either direction). Returns updated index, pixel-continuous offset,
     * and updated [Slot] geometry so variable-height rows stay aligned even across rapid multi-frame drags.
     */
    fun stepSwapWithSlots(
        currentIndex: Int,
        dragOffsetPx: Float,
        slots: List<Slot>,
        dragDirection: Int = 0,
    ): StepSwapResult {
        if (currentIndex !in slots.indices || slots.size < 2) {
            return StepSwapResult(currentIndex, dragOffsetPx, slots)
        }
        var idx = currentIndex
        var offset = dragOffsetPx
        val workingSlots = slots.toMutableList()
        var steps = 0
        while (steps < workingSlots.size) {
            val cur = workingSlots[idx]
            if (idx > 0 && offset < 0f && dragDirection <= 0) {
                val prev = workingSlots[idx - 1]
                val draggedTop = cur.topPx + offset
                if (draggedTop < prev.centerPx) {
                    val delta = cur.topPx - prev.topPx
                    val movedCur = Slot(topPx = prev.topPx, heightPx = cur.heightPx)
                    val movedPrev = Slot(topPx = prev.topPx + cur.heightPx, heightPx = prev.heightPx)
                    workingSlots[idx - 1] = movedCur
                    workingSlots[idx] = movedPrev
                    idx -= 1
                    offset += delta
                    steps += 1
                    continue
                }
            }
            if (idx < workingSlots.lastIndex && offset > 0f && dragDirection >= 0) {
                val next = workingSlots[idx + 1]
                val draggedBottom = cur.bottomPx + offset
                if (draggedBottom > next.centerPx) {
                    val delta = next.bottomPx - cur.bottomPx
                    val movedNext = Slot(topPx = cur.topPx, heightPx = next.heightPx)
                    val movedCur = Slot(topPx = cur.topPx + next.heightPx, heightPx = cur.heightPx)
                    workingSlots[idx] = movedNext
                    workingSlots[idx + 1] = movedCur
                    idx += 1
                    offset -= delta
                    steps += 1
                    continue
                }
            }
            break
        }
        return StepSwapResult(idx, offset, workingSlots)
    }

    /** Convenience wrapper returning `(nextIndex, adjustedOffsetPx)`. */
    fun stepSwap(
        currentIndex: Int,
        dragOffsetPx: Float,
        slots: List<Slot>,
        dragDirection: Int = 0,
    ): Pair<Int, Float> = stepSwapWithSlots(currentIndex, dragOffsetPx, slots, dragDirection).let { it.index to it.offsetPx }

    /** Clamp vertical drag offset so the dragged row stays within the reorderable node list bounds. */
    fun clampDragOffset(
        currentIndex: Int,
        dragOffsetPx: Float,
        slots: List<Slot>,
    ): Float {
        if (currentIndex !in slots.indices || slots.isEmpty()) return 0f
        val cur = slots[currentIndex]
        val minOffset = slots.first().topPx - cur.topPx
        val maxOffset = slots.last().bottomPx - cur.bottomPx
        return dragOffsetPx.coerceIn(minOffset, maxOffset)
    }

    /** 1-based priority badge text: `#1`, `#2`, … */
    fun priorityBadge(index: Int): String = "#${index + 1}"
}

/**
 * Pure state machine driving live drag-to-reorder preview, slot swaps, haptic triggers, and single atomic commit on drop.
 * Safe to instantiate and unit-test directly on JVM without Compose runtime.
 */
@Stable
internal class ClashDragReorderState(
    private val onDragActiveChanged: (Boolean) -> Unit = {},
    private val onHapticStart: () -> Unit = {},
    private val onHapticSwap: () -> Unit = {},
    private val onCommit: (List<String>) -> Unit = {},
) {
    var draggedNode by mutableStateOf<String?>(null)
        private set
    var previewOrder by mutableStateOf<List<String>>(emptyList())
        private set
    var dragOffsetPx by mutableFloatStateOf(0f)
        private set

    private var initialOrder: List<String> = emptyList()
    private val measuredSlots = LinkedHashMap<Int, ClashNodeReorder.Slot>()

    val isDragging: Boolean get() = draggedNode != null

    /** Sync authoritative external list when not actively dragging (or reconcile/abort cleanly during drag). */
    fun syncExternal(nodes: List<String>) {
        measuredSlots.keys.removeAll { it >= nodes.size }
        val active = draggedNode
        if (active == null) {
            previewOrder = nodes
            return
        }
        if (active !in nodes || nodes.size < 2) {
            cancelDrag()
            previewOrder = nodes
            return
        }
        val reconciledPreview = ClashNodeReorder.reconcileOrder(nodes, previewOrder)
        if (reconciledPreview != previewOrder) {
            previewOrder = reconciledPreview
            initialOrder = ClashNodeReorder.reconcileOrder(nodes, initialOrder)
            val idx = reconciledPreview.indexOf(active)
            val slots = currentSlotsSnapshot()
            if (idx >= 0 && slots.size == reconciledPreview.size) {
                dragOffsetPx = ClashNodeReorder.clampDragOffset(idx, dragOffsetPx, slots)
            } else {
                dragOffsetPx = 0f
            }
        }
    }

    fun reportSlot(index: Int, topPx: Float, heightPx: Float) {
        if (heightPx > 0f) {
            measuredSlots[index] = ClashNodeReorder.Slot(topPx = topPx, heightPx = heightPx)
        }
    }

    fun startDrag(node: String, currentNodes: List<String>): Boolean {
        if (draggedNode != null || currentNodes.size < 2 || node !in currentNodes) return false
        initialOrder = currentNodes
        previewOrder = currentNodes
        draggedNode = node
        dragOffsetPx = 0f
        onDragActiveChanged(true)
        onHapticStart()
        return true
    }

    fun dragBy(deltaY: Float) {
        val node = draggedNode ?: return
        val curIdx = previewOrder.indexOf(node)
        if (curIdx < 0) {
            cancelDrag()
            return
        }
        val slots = currentSlotsSnapshot()
        val rawOffset = dragOffsetPx + deltaY
        val direction = when {
            deltaY < 0f -> -1
            deltaY > 0f -> 1
            else -> 0
        }
        if (slots.size == previewOrder.size) {
            val res = ClashNodeReorder.stepSwapWithSlots(curIdx, rawOffset, slots, direction)
            if (res.index != curIdx) {
                previewOrder = ClashNodeReorder.moveItem(previewOrder, curIdx, res.index)
                res.slots.forEachIndexed { index, slot -> measuredSlots[index] = slot }
                dragOffsetPx = ClashNodeReorder.clampDragOffset(res.index, res.offsetPx, res.slots)
                onHapticSwap()
                return
            }
            dragOffsetPx = ClashNodeReorder.clampDragOffset(curIdx, rawOffset, slots)
            return
        }
        dragOffsetPx = rawOffset
    }

    fun finishDrag() {
        if (draggedNode == null) return
        val committed = previewOrder
        val before = initialOrder
        draggedNode = null
        dragOffsetPx = 0f
        initialOrder = emptyList()
        onDragActiveChanged(false)
        if (committed != before && committed.size >= 2) {
            onCommit(committed)
        }
    }

    fun cancelDrag() {
        if (draggedNode == null) return
        val before = initialOrder
        draggedNode = null
        dragOffsetPx = 0f
        initialOrder = emptyList()
        previewOrder = before
        onDragActiveChanged(false)
    }

    private fun currentSlotsSnapshot(): List<ClashNodeReorder.Slot> {
        val count = previewOrder.size
        if (count == 0) return emptyList()
        val list = ArrayList<ClashNodeReorder.Slot>(count)
        for (i in 0 until count) {
            val s = measuredSlots[i] ?: return emptyList()
            list.add(s)
        }
        return list
    }
}

/** Remember a [ClashDragReorderState] wired to [ClashModel] haptics, poll pause, and single atomic save on drop. */
@Composable
internal fun rememberClashDragReorderState(
    clash: ClashModel,
    service: com.agentswitch.kit.api.ClashService,
): ClashDragReorderState {
    val haptic = LocalHapticFeedback.current
    val state = remember(clash, service) {
        ClashDragReorderState(
            onDragActiveChanged = { active -> if (active) clash.beginReorder() else clash.endReorder() },
            onHapticStart = { haptic.performHapticFeedback(HapticFeedbackType.LongPress) },
            onHapticSwap = { haptic.performHapticFeedback(HapticFeedbackType.TextHandleMove) },
            onCommit = { order -> clash.reorderNodes(service, order) },
        )
    }
    DisposableEffect(state) {
        onDispose { state.cancelDrag() }
    }
    return state
}

/** Priority rank badge (`#1`, `#2`, …), styled for Classic and Pixel looks. */
@Composable
internal fun ClashPriorityBadge(index: Int, active: Boolean = false) {
    val classic = LocalLook.current.isClassic
    val text = ClashNodeReorder.priorityBadge(index)
    val fg = when {
        active -> Theme.signal
        index == 0 -> Theme.signal
        else -> Theme.secondaryInk
    }
    if (classic) {
        Box(
            Modifier
                .clip(RoundedCornerShape(6.dp))
                .background(if (index == 0 || active) Theme.signal.copy(alpha = 0.12f) else Theme.raised)
                .padding(horizontal = 6.dp, vertical = 2.dp),
            contentAlignment = Alignment.Center,
        ) {
            Text(text, color = fg, style = mono(11, FontWeight.SemiBold), maxLines = 1)
        }
    } else {
        Text(
            text,
            color = if (index == 0 || active) Theme.ink else Theme.secondaryInk,
            style = mono(12, FontWeight.SemiBold),
            maxLines = 1,
        )
    }
}

/**
 * Dedicated vertical drag handle (`≡` 3-bar grip) with a generous 40x44dp touch target.
 * Consumes vertical drag gestures directly so dragging NEVER conflicts with `SwipeRow` delete or `ProxyPage` scroll.
 */
@Composable
internal fun ClashDragHandle(
    node: String,
    index: Int,
    nodesProvider: () -> List<String>,
    dragState: ClashDragReorderState,
) {
    val classic = LocalLook.current.isClassic
    val active = dragState.draggedNode == node
    val latestNodesProvider by rememberUpdatedState(nodesProvider)
    val barColor = when {
        active && classic -> Theme.signal
        active -> Theme.ink
        else -> Theme.secondaryInk
    }
    Box(
        Modifier
            .width(36.dp)
            .heightIn(min = 40.dp)
            .semantics { contentDescription = "拖动调整 $node 优先级，当前第 ${index + 1} 位" }
            .pointerInput(node, dragState) {
                detectVerticalDragGestures(
                    onDragStart = {
                        dragState.startDrag(node, latestNodesProvider())
                    },
                    onVerticalDrag = { change, dragAmount ->
                        if (dragState.draggedNode == node) {
                            change.consume()
                            dragState.dragBy(dragAmount)
                        }
                    },
                    onDragEnd = {
                        if (dragState.draggedNode == node) {
                            dragState.finishDrag()
                        }
                    },
                    onDragCancel = {
                        if (dragState.draggedNode == node) {
                            dragState.cancelDrag()
                        }
                    },
                )
            },
        contentAlignment = Alignment.Center,
    ) {
        Column(
            verticalArrangement = Arrangement.spacedBy(3.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
        ) {
            repeat(3) {
                Box(
                    Modifier
                        .width(if (classic) 14.dp else 12.dp)
                        .height(if (classic) 1.5.dp else 2.dp)
                        .then(if (classic) Modifier.clip(RoundedCornerShape(1.dp)) else Modifier)
                        .background(barColor),
                )
            }
        }
    }
}

/**
 * Reorderable vertical list of Clash priority nodes with:
 * - Stable `key(node)` identity so pointer drags survive live index swaps without interruption.
 * - Real-time translation + Classic elevation / Pixel crisp frame lift on the active row (`reduceMotion` aware).
 * - Swipe-to-delete automatically disabled while dragging (`gesturesEnabled = swipeEnabled && !dragState.isDragging`).
 * - TalkBack / Switch Access `customActions` (`上移优先级`, `下移优先级`, `移除节点`) on every row.
 */
@Composable
internal fun ClashDraggableNodesColumn(
    nodes: List<String>,
    dragState: ClashDragReorderState,
    firstSectionRow: Boolean,
    swipeToDelete: Boolean,
    onMoveBy: (node: String, by: Int) -> Unit,
    onRemove: (node: String) -> Unit,
    rowContent: @Composable (
        node: String,
        index: Int,
        isFirst: Boolean,
        isDragged: Boolean,
        canReorder: Boolean,
        dragHandle: @Composable RowScope.() -> Unit,
    ) -> Unit,
) {
    LaunchedEffect(nodes) {
        dragState.syncExternal(nodes)
    }
    val displayed = if (dragState.isDragging && dragState.draggedNode in nodes && nodes.size > 1) {
        dragState.previewOrder
    } else {
        nodes
    }
    val canReorder = displayed.size > 1
    val classic = LocalLook.current.isClassic
    val still = reduceMotion()

    Column(Modifier.fillMaxWidth()) {
        displayed.forEachIndexed { index, node ->
            key(node) {
                val isDragged = dragState.draggedNode == node
                val isFirst = firstSectionRow && index == 0
                val a11yModifier = Modifier.semantics {
                    val actions = ArrayList<CustomAccessibilityAction>(3)
                    if (index > 0) {
                        actions.add(
                            CustomAccessibilityAction("上移优先级至 #${index}") {
                                onMoveBy(node, -1)
                                true
                            },
                        )
                    }
                    if (index < displayed.lastIndex) {
                        actions.add(
                            CustomAccessibilityAction("下移优先级至 #${index + 2}") {
                                onMoveBy(node, 1)
                                true
                            },
                        )
                    }
                    actions.add(
                        CustomAccessibilityAction("移除节点") {
                            onRemove(node)
                            true
                        },
                    )
                    customActions = actions
                }
                val itemModifier = Modifier
                    .fillMaxWidth()
                    .zIndex(if (isDragged) 1f else 0f)
                    .onGloballyPositioned { coords ->
                        dragState.reportSlot(
                            index = index,
                            topPx = coords.positionInParent().y,
                            heightPx = coords.size.height.toFloat(),
                        )
                    }
                    .graphicsLayer {
                        if (isDragged) {
                            translationY = dragState.dragOffsetPx
                            if (!still) {
                                scaleX = 1.015f
                                scaleY = 1.015f
                            }
                            if (classic) {
                                shadowElevation = 10.dp.toPx()
                            }
                        }
                    }
                    .then(
                        when {
                            isDragged && classic -> Modifier.background(Theme.raised)
                            isDragged -> Modifier.background(Theme.raised).border(1.dp, Theme.ink)
                            else -> Modifier
                        },
                    )
                    .then(a11yModifier)

                val handle: @Composable RowScope.() -> Unit = {
                    if (canReorder) {
                        ClashDragHandle(
                            node = node,
                            index = index,
                            nodesProvider = { if (dragState.isDragging) dragState.previewOrder else nodes },
                            dragState = dragState,
                        )
                    }
                }

                Box(itemModifier) {
                    if (swipeToDelete) {
                        SwipeRow(
                            onDelete = { onRemove(node) },
                            enabled = !dragState.isDragging,
                        ) {
                            rowContent(node, index, isFirst, isDragged, canReorder, handle)
                        }
                    } else {
                        rowContent(node, index, isFirst, isDragged, canReorder, handle)
                    }
                }
            }
        }
    }
}
