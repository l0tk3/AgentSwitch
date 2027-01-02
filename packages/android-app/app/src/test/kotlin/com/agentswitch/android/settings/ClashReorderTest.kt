package com.agentswitch.android.settings

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

/**
 * Deterministic JVM unit tests for [ClashNodeReorder] and [ClashDragReorderState] (`#8597`):
 * - Priority rank formatting (`#1`, `#2`, …)
 * - Atomic whole-list reconciliation against concurrent server additions/removals/duplicates
 * - Uniform & variable-height slot swap math (pixel continuity + multi-row fast drag + clamping)
 * - Drag lifecycle: live preview, haptics, single commit on drop, no-op skip, cancel/dispose rollback, external drop abort
 */
class ClashReorderTest {

    @Test
    fun priorityBadgeAndMoveItemAndReconcileOrder() {
        assertEquals("#1", ClashNodeReorder.priorityBadge(0))
        assertEquals("#2", ClashNodeReorder.priorityBadge(1))
        assertEquals("#10", ClashNodeReorder.priorityBadge(9))

        val base = listOf("HK-1", "JP-2", "US-3", "SG-4")
        assertEquals(listOf("US-3", "HK-1", "JP-2", "SG-4"), ClashNodeReorder.moveItem(base, 2, 0))
        assertEquals(listOf("JP-2", "US-3", "SG-4", "HK-1"), ClashNodeReorder.moveItem(base, 0, 3))
        assertEquals(base, ClashNodeReorder.moveItem(base, 1, 1))
        assertEquals(base, ClashNodeReorder.moveItem(base, -1, 2))
        assertEquals(base, ClashNodeReorder.moveItem(base, 1, 9))

        // Reconcile normal reorder
        assertEquals(
            listOf("US-3", "HK-1", "JP-2"),
            ClashNodeReorder.reconcileOrder(live = listOf("HK-1", "JP-2", "US-3"), desired = listOf("US-3", "HK-1", "JP-2")),
        )
        // Reconcile concurrent removal: deleted node is NEVER resurrected
        assertEquals(
            listOf("US-3", "HK-1"),
            ClashNodeReorder.reconcileOrder(live = listOf("HK-1", "US-3"), desired = listOf("US-3", "HK-1", "JP-2")),
        )
        // Reconcile concurrent addition: newly added node is preserved at tail
        assertEquals(
            listOf("US-3", "HK-1", "JP-2", "DE-5"),
            ClashNodeReorder.reconcileOrder(live = listOf("HK-1", "JP-2", "US-3", "DE-5"), desired = listOf("US-3", "HK-1", "JP-2")),
        )
        // Reconcile duplicate defense
        assertEquals(
            listOf("JP-2", "HK-1"),
            ClashNodeReorder.reconcileOrder(live = listOf("HK-1", "JP-2"), desired = listOf("JP-2", "JP-2", "HK-1")),
        )
        // Single / empty lists stay untouched
        assertEquals(listOf("HK-1"), ClashNodeReorder.reconcileOrder(listOf("HK-1"), listOf("JP-2")))
        assertEquals(emptyList(), ClashNodeReorder.reconcileOrder(emptyList(), listOf("HK-1")))
    }

    @Test
    fun stepSwapMaintainsPixelContinuityForUniformAndVariableRowHeights() {
        // Uniform 100px slots
        val uniform = listOf(
            ClashNodeReorder.Slot(0f, 100f),
            ClashNodeReorder.Slot(100f, 100f),
            ClashNodeReorder.Slot(200f, 100f),
        )
        // Below midpoint threshold (-45px: draggedTop 155 >= 150) -> no swap
        val (noSwapIdx, noSwapOff) = ClashNodeReorder.stepSwap(2, -45f, uniform, dragDirection = -1)
        assertEquals(2, noSwapIdx)
        assertEquals(-45f, noSwapOff)

        // Past neighbor midpoint (-55px: draggedTop 145 < 150) -> swaps 2 -> 1, visual top preserved: 200 - 55 == 100 + 45 == 145
        val (upIdx, upOff) = ClashNodeReorder.stepSwap(2, -55f, uniform, dragDirection = -1)
        assertEquals(1, upIdx)
        assertEquals(45f, upOff)

        // Fast jump across 2 rows in one frame (-160px): 2 -> 0, visual top preserved: 200 - 160 == 0 + 40 == 40
        val (fastUpIdx, fastUpOff) = ClashNodeReorder.stepSwap(2, -160f, uniform, dragDirection = -1)
        assertEquals(0, fastUpIdx)
        assertEquals(40f, fastUpOff)

        // Variable heights: [80px, 120px, 90px]
        val variable = listOf(
            ClashNodeReorder.Slot(0f, 80f),
            ClashNodeReorder.Slot(80f, 120f),
            ClashNodeReorder.Slot(200f, 90f),
        )
        // Drag slot 0 (80px) down by +70px -> draggedBottom = 150 > slot1 center 140 -> swaps 0 -> 1, delta = 120 -> offset = -50
        // Visual top before = 0 + 70 = 70; after swap slot 0 sits at top=120 with offset=-50 -> visual top = 70 (exact!)
        val (varDownIdx, varDownOff) = ClashNodeReorder.stepSwap(0, 70f, variable, dragDirection = 1)
        assertEquals(1, varDownIdx)
        assertEquals(-50f, varDownOff)

        // Clamp keeps dragged row strictly inside [0..290]
        assertEquals(-200f, ClashNodeReorder.clampDragOffset(2, -500f, variable))
        assertEquals(0f, ClashNodeReorder.clampDragOffset(2, 200f, variable))
        assertEquals(210f, ClashNodeReorder.clampDragOffset(0, 500f, variable))
    }

    @Test
    fun dragReorderStateLivePreviewHapticsSingleCommitNoOpAndCancel() {
        val activeEvents = ArrayList<Boolean>()
        var startHaptics = 0
        var swapHaptics = 0
        val commits = ArrayList<List<String>>()
        val state = ClashDragReorderState(
            onDragActiveChanged = { activeEvents.add(it) },
            onHapticStart = { startHaptics += 1 },
            onHapticSwap = { swapHaptics += 1 },
            onCommit = { commits.add(it) },
        )
        val initial = listOf("A", "B", "C")
        state.syncExternal(initial)
        for (i in 0..2) state.reportSlot(i, topPx = i * 100f, heightPx = 100f)

        // Single-item or unknown node cannot start drag
        assertFalse(state.startDrag("A", listOf("A")))
        assertFalse(state.startDrag("Z", initial))
        assertFalse(state.isDragging)
        assertEquals(0, startHaptics)

        // 1) Drag C from #3 -> #1 and drop -> 1 start haptic, 2 swap haptics, 1 atomic commit!
        assertTrue(state.startDrag("C", initial))
        assertTrue(state.isDragging)
        assertEquals("C", state.draggedNode)
        assertEquals(listOf(true), activeEvents)
        assertEquals(1, startHaptics)

        state.dragBy(-110f) // C crosses B -> [A, C, B]
        assertEquals(listOf("A", "C", "B"), state.previewOrder)
        assertEquals(1, swapHaptics)

        state.dragBy(-100f) // C crosses A -> [C, A, B]
        assertEquals(listOf("C", "A", "B"), state.previewOrder)
        assertEquals(2, swapHaptics)

        state.finishDrag()
        assertFalse(state.isDragging)
        assertNull(state.draggedNode)
        assertEquals(0f, state.dragOffsetPx)
        assertEquals(listOf(true, false), activeEvents)
        assertEquals(listOf(listOf("C", "A", "B")), commits)

        // 2) Drag down and back to original slot -> 0 commits!
        val afterFirst = listOf("C", "A", "B")
        state.syncExternal(afterFirst)
        assertTrue(state.startDrag("C", afterFirst))
        state.dragBy(60f) // crosses A's midpoint (160 > 150) -> [A, C, B], offset = -40
        assertEquals(listOf("A", "C", "B"), state.previewOrder)
        state.dragBy(-20f) // crosses back past A's midpoint (draggedTop 40 < 50) -> [C, A, B]
        assertEquals(afterFirst, state.previewOrder)
        state.finishDrag()
        assertEquals(1, commits.size, "no-op drop back to original index must not commit")

        // 3) Cancel mid-drag reverts preview and does NOT commit!
        assertTrue(state.startDrag("B", afterFirst))
        state.dragBy(-60f)
        assertEquals(listOf("C", "B", "A"), state.previewOrder)
        state.cancelDrag()
        assertFalse(state.isDragging)
        assertEquals(afterFirst, state.previewOrder)
        assertEquals(1, commits.size, "canceled drag must not commit")

        // 4) External removal of actively dragged node aborts drag cleanly without committing
        assertTrue(state.startDrag("B", afterFirst))
        state.syncExternal(listOf("C", "A"))
        assertFalse(state.isDragging)
        assertEquals(listOf("C", "A"), state.previewOrder)
        assertEquals(1, commits.size)

        // 5) External removal/addition of a DIFFERENT node during drag reconciles without resurrecting on cancel
        val three = listOf("C", "A", "B")
        state.syncExternal(three)
        for (i in 0..2) state.reportSlot(i, topPx = i * 100f, heightPx = 100f)
        assertTrue(state.startDrag("C", three))
        state.dragBy(60f) // [A, C, B]
        assertEquals(listOf("A", "C", "B"), state.previewOrder)
        state.syncExternal(listOf("C", "A")) // B removed externally while C is dragged
        assertTrue(state.isDragging)
        assertEquals(listOf("A", "C"), state.previewOrder)
        state.cancelDrag() // reverts to reconciled [C, A], never resurrects B!
        assertEquals(listOf("C", "A"), state.previewOrder)
        assertEquals(1, commits.size)
    }

    @Test
    fun variableHeightConsecutiveDragsUpdateMeasuredSlotsImmediately() {
        val commits = ArrayList<List<String>>()
        val state = ClashDragReorderState(onCommit = { commits.add(it) })
        val nodes = listOf("Small", "Tall", "Mid")
        state.syncExternal(nodes)
        state.reportSlot(0, topPx = 0f, heightPx = 60f)
        state.reportSlot(1, topPx = 60f, heightPx = 160f)
        state.reportSlot(2, topPx = 220f, heightPx = 80f)

        assertTrue(state.startDrag("Small", nodes))
        // Move Small (60px) down past Tall (center 140) without any intermediate reportSlot call
        state.dragBy(90f) // draggedBottom = 60 + 90 = 150 > 140 -> swaps to index 1 (top=160, h=60), offset = 90 - 160 = -70
        assertEquals(listOf("Tall", "Small", "Mid"), state.previewOrder)
        // Next drag event immediately crosses Mid (top=220, center=260) using updated slot geometry!
        state.dragBy(120f) // offset = 50, draggedBottom = 220 + 50 = 270 > 260 -> swaps to index 2
        assertEquals(listOf("Tall", "Mid", "Small"), state.previewOrder)
        state.finishDrag()
        assertEquals(listOf(listOf("Tall", "Mid", "Small")), commits)
    }
}
