package com.agentswitch.android.settings

import com.agentswitch.kit.api.ClashGroup
import com.agentswitch.kit.api.ClashManual
import com.agentswitch.kit.api.ClashService
import com.agentswitch.kit.api.ClashServiceNodes
import com.agentswitch.kit.api.ClashServiceState
import com.agentswitch.kit.api.ClashView
import com.agentswitch.kit.support.KitJson
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class ClashProxyGroupSummaryTest {

    @Test
    fun manualSummaryCoversLiveAutomaticAndSpecificNode() {
        assertEquals(
            ClashGroupSummary.Row("Not in Clash"),
            ClashGroupSummary.manual(ClashManual(live = false, now = "Manual自动选择", autoNow = "JP-01", auto = "Manual自动选择")),
        )
        assertEquals(
            ClashGroupSummary.Row("Automatic → JP-01"),
            ClashGroupSummary.manual(ClashManual(live = true, now = "Manual自动选择", autoNow = "JP-01", auto = "Manual自动选择")),
        )
        assertEquals(
            ClashGroupSummary.Row("Automatic"),
            ClashGroupSummary.manual(ClashManual(live = true, now = "Manual自动选择", autoNow = null, auto = "Manual自动选择")),
        )
        assertEquals(
            ClashGroupSummary.Row("SG-02"),
            ClashGroupSummary.manual(ClashManual(live = true, now = "SG-02", autoNow = "JP-01", auto = "Manual自动选择")),
        )
    }

    @Test
    fun serviceSummaryCoversDefaultGoneNotInClashAutomaticAndNode() {
        val base = ClashDemo.view()

        // Default when no nodes selected
        val emptyView = base.copy(settings = base.settings.with(ClashService.Grok, ClashServiceNodes(emptyList())))
        assertEquals(ClashGroupSummary.Row("Default"), ClashGroupSummary.service(emptyView, ClashService.Grok))

        // Gone (warning) when every selected node is missing
        val goneState = ClashServiceState(group = "Claude", auto = "Claude自动选择", live = true, now = "Claude自动选择", missing = listOf("JP-old"))
        val goneView = replaceServiceState(
            base.copy(settings = base.settings.with(ClashService.Claude, ClashServiceNodes(listOf("JP-old")))),
            ClashService.Claude,
            goneState,
        )
        val goneRow = ClashGroupSummary.service(goneView, ClashService.Claude)
        assertEquals("Gone", goneRow.text)
        assertTrue(goneRow.warning)

        // Not in Clash when live == false
        val offlineState = ClashServiceState(group = "Claude", auto = "Claude自动选择", live = false, now = null, missing = emptyList())
        val offlineView = replaceServiceState(
            base.copy(settings = base.settings.with(ClashService.Claude, ClashServiceNodes(listOf("JP-01")))),
            ClashService.Claude,
            offlineState,
        )
        val offlineRow = ClashGroupSummary.service(offlineView, ClashService.Claude)
        assertEquals("Not in Clash", offlineRow.text)
        assertFalse(offlineRow.warning)

        // Automatic with autoNow
        val autoState = ClashServiceState(group = "Claude", auto = "Claude自动选择", live = true, now = "Claude自动选择", autoNow = "JP-01", missing = emptyList())
        val autoView = replaceServiceState(offlineView, ClashService.Claude, autoState)
        assertEquals(ClashGroupSummary.Row("Automatic → JP-01"), ClashGroupSummary.service(autoView, ClashService.Claude))

        // Specific selected node
        val pinnedState = ClashServiceState(group = "Claude", auto = "Claude自动选择", live = true, now = "US-01", autoNow = "JP-01", missing = emptyList())
        val pinnedView = replaceServiceState(offlineView, ClashService.Claude, pinnedState)
        assertEquals(ClashGroupSummary.Row("US-01"), ClashGroupSummary.service(pinnedView, ClashService.Claude))
    }

    @Test
    fun groupSummaryUsesCurrentSelectionOrEmpty() {
        assertEquals(ClashGroupSummary.Row("HK-01"), ClashGroupSummary.group(ClashGroup(name = "Media", now = "HK-01", members = listOf("HK-01"))))
        assertEquals(ClashGroupSummary.Row(""), ClashGroupSummary.group(ClashGroup(name = "Media", now = null, members = emptyList())))
    }

    @Test
    fun browserProxyTargetUsesSharedBrowserTitle() {
        assertEquals("Shared Browser", ProxyTarget.Browser.title)
    }

    private fun replaceServiceState(view: ClashView, service: ClashService, state: ClashServiceState): ClashView {
        val raw = KitJson.encodeToString(ClashView.serializer(), view)
        val root = KitJson.parseToJsonElement(raw) as kotlinx.serialization.json.JsonObject
        val servicesObj = (root["services"] as? kotlinx.serialization.json.JsonObject)?.toMutableMap() ?: mutableMapOf()
        servicesObj[service.rawValue] = KitJson.parseToJsonElement(KitJson.encodeToString(ClashServiceState.serializer(), state))
        val updated = kotlinx.serialization.json.JsonObject(root + ("services" to kotlinx.serialization.json.JsonObject(servicesObj)))
        return KitJson.decodeFromJsonElement(ClashView.serializer(), updated)
    }
}
