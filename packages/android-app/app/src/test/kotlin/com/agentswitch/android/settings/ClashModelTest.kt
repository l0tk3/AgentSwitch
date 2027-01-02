package com.agentswitch.android.settings

import com.agentswitch.kit.api.APIEndpoint
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.ClashService
import com.agentswitch.kit.api.ClashSettings
import com.agentswitch.kit.api.ClashTemplate
import com.agentswitch.kit.api.ClashView
import com.agentswitch.kit.api.EndpointKind
import com.agentswitch.kit.api.FixedEndpoint
import com.agentswitch.kit.api.HTTPRequest
import com.agentswitch.kit.api.HTTPResponse
import com.agentswitch.kit.api.HTTPTransport
import com.agentswitch.kit.api.setClashNode
import com.agentswitch.kit.api.updateClashSubscription
import com.agentswitch.kit.support.KitJson
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.async
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.yield

/** The Clash page shows what the last change left, however the answers and the page's own readings cross. */
class ClashModelTest {
    /** A Mac whose every answer waits to be given: its Clash version tells which was shown. */
    private class Mac : HTTPTransport {
        val asked = mutableListOf<CompletableDeferred<String>>()
        val api = AgentSwitchAPI(endpoints = FixedEndpoint(APIEndpoint(host = "192.0.2.1", port = 4713, kind = EndpointKind.Lan)), transport = this, token = "fake")
        override suspend fun send(request: HTTPRequest): Pair<ByteArray, HTTPResponse> {
            val gate = CompletableDeferred<String>().also { asked.add(it) }
            return ClashDemo.view().copy(version = gate.await()).let { KitJson.encodeToString(ClashView.serializer(), it) }.toByteArray() to
                HTTPResponse(200, mapOf("Content-Type" to "application/json"))
        }
        override suspend fun <T> stream(request: HTTPRequest, read: suspend (HTTPResponse, Flow<ByteArray>) -> T): T = error("not used")
    }

    private fun run(block: suspend CoroutineScope.(Mac, ClashModel) -> Unit) = runBlocking {
        withTimeout(5000) {
            val mac = Mac()
            val clash = ClashModel(this, mac.api, { throw it })
            val first = launch { clash.load() }
            until { mac.asked.size == 1 }
            mac.asked[0].complete("start")
            first.join()
            block(mac, clash)
        }
    }

    private suspend fun until(what: () -> Boolean) { while (!what()) yield() }

    @Test
    fun aReadingBegunBeforeAChangeIsNotShownOverIt() = run { mac, clash ->
        val reading = launch { clash.load() }
        until { mac.asked.size == 2 }
        clash.run { it.setClashNode("a", off = true) }
        until { mac.asked.size == 3 }
        mac.asked[2].complete("changed")
        until { clash.view?.version == "changed" }
        mac.asked[1].complete("before")
        reading.join()
        assertEquals("changed", clash.view?.version)
        assertFalse(clash.busy)
        // The next reading is shown.
        val next = launch { clash.load() }
        until { mac.asked.size == 4 }
        mac.asked[3].complete("later")
        next.join()
        assertEquals("later", clash.view?.version)
    }

    @Test
    fun aChangeIsSentWhenTheOneBeforeItIsAnswered() = run { mac, clash ->
        clash.fetch { it.updateClashSubscription("ab") }
        until { mac.asked.size == 2 }
        clash.run { it.setClashNode("b", off = true) }
        settle()
        assertEquals(2, mac.asked.size)
        mac.asked[1].complete("updated")
        until { mac.asked.size == 3 }
        assertEquals("updated", clash.view?.version)
        mac.asked[2].complete("both")
        until { !clash.busy }
        assertEquals("both", clash.view?.version)
    }

    /** A Mac that keeps what it is sent; the first change waits for [hold], and those in [refused] (by number) fail. */
    private class Keeping(private val refused: Set<Int> = emptySet()) : HTTPTransport {
        var settings = ClashDemo.view().settings
        val hold = CompletableDeferred<Unit>()
        var changes = 0
        val api = AgentSwitchAPI(endpoints = FixedEndpoint(APIEndpoint(host = "192.0.2.1", port = 4713, kind = EndpointKind.Lan)), transport = this, token = "fake")
        override suspend fun send(request: HTTPRequest): Pair<ByteArray, HTTPResponse> {
            val path = java.net.URI(request.url).path
            if (path != "/clash") {
                val mine = ++changes
                if (mine == 1) hold.await()
                if (mine in refused) return """{"error":"refused $mine"}""".toByteArray() to HTTPResponse(400, emptyMap())
                if (path == "/clash/settings") settings = KitJson.decodeFromString(ClashSettings.serializer(), String(request.body!!))
            }
            return KitJson.encodeToString(ClashView.serializer(), ClashDemo.view().copy(settings = settings)).toByteArray() to HTTPResponse(200, emptyMap())
        }
        override suspend fun <T> stream(request: HTTPRequest, read: suspend (HTTPResponse, Flow<ByteArray>) -> T): T = error("not used")
    }

    private suspend fun settle() { repeat(20) { yield() } }

    private fun keeping(mac: Keeping, block: suspend CoroutineScope.(ClashModel) -> Unit) = runBlocking {
        withTimeout(5000) {
            val clash = ClashModel(this, mac.api, {})
            clash.load()
            block(clash)
        }
    }

    @Test
    fun changesAskedInARowAreAllKept() {
        val mac = Keeping()
        val before = mac.settings
        keeping(mac) { clash ->
            clash.change { it.copy(direct = it.direct + "example.test") }
            clash.change { it.copy(dns = it.dns.copy(on = !before.dns.on)) }
            clash.addNode(ClashService.Claude, "one")
            clash.addNode(ClashService.Claude, "two")
            clash.moveNode(ClashService.Claude, "two", -1)
            val kept = async { clash.keep(ClashTemplate.Block, "DOMAIN-SUFFIX,ads.test") }
            settle()
            assertEquals(1, mac.changes)
            mac.hold.complete(Unit)
            assertEquals(null, kept.await())
            until { !clash.busy }
            assertEquals(before.direct + "example.test", mac.settings.direct)
            assertEquals(!before.dns.on, mac.settings.dns.on)
            assertEquals(before[ClashService.Claude].nodes + listOf("two", "one"), mac.settings[ClashService.Claude].nodes)
            assertEquals(listOf("DOMAIN-SUFFIX,ads.test"), mac.settings.templates[ClashTemplate.Block].rules)
            assertEquals(mac.settings, clash.view?.settings)
        }
    }

    @Test
    fun aFailureIsNotClearedByAChangeAskedBeforeItWasSaid() {
        val mac = Keeping(refused = setOf(2))
        keeping(mac) { clash ->
            clash.fetch { it.updateClashSubscription("ab") }
            clash.run { it.setClashNode("a", off = true) }
            clash.run { it.setClashNode("b", off = true) }
            settle()
            mac.hold.complete(Unit)
            until { !clash.busy }
            assertEquals("refused 2", clash.error)
            // One asked for after it was said clears it.
            clash.run { it.setClashNode("a", off = true) }
            settle()
            until { !clash.busy }
            assertEquals(null, clash.error)
        }
    }

    @Test
    fun setTunUpdatesStateAndSurfacesRefusalInline() {
        val mac = Keeping(refused = setOf(2))
        keeping(mac) { clash ->
            clash.setTun(false)
            settle()
            mac.hold.complete(Unit)
            until { !clash.togglingTun }
            assertEquals(null, clash.tunError)

            // Refused toggle surfaces inline in `tunError` and releases `togglingTun`.
            clash.setTun(true)
            settle()
            until { !clash.togglingTun }
            assertEquals("refused 2", clash.tunError)

            // Next successful toggle clears `tunError`.
            clash.setTun(false)
            settle()
            until { !clash.togglingTun }
            assertEquals(null, clash.tunError)
        }
    }

    @Test
    fun howItWorksCopyHasCompleteBilingualSections() {
        for (content in listOf(ClashHowItWorksCopy.en, ClashHowItWorksCopy.zh)) {
            assertEquals(2, content.sections.size)
            assertEquals(2, content.sections[0].items.size)
            assertEquals(4, content.sections[1].items.size)
            for (section in content.sections) {
                for (item in section.items) {
                    assertFalse(item.title.isBlank())
                    assertFalse(item.body.isBlank())
                }
            }
        }
    }

    @Test
    fun reorderNodesSavesAtomicallyInOnePutPausesPollAndRollsBackOnError() {
        val mac = Keeping(refused = setOf(2))
        val initialNodes = listOf("HK-1", "JP-2", "US-3")
        mac.settings = mac.settings.with(ClashService.Claude, com.agentswitch.kit.api.ClashServiceNodes(initialNodes))
        keeping(mac) { clash ->
            assertEquals(initialNodes, clash.displayNodes(ClashService.Claude))
            assertFalse(clash.busy)

            // 1) Dragging pauses 15s poll via `busy`
            clash.beginReorder()
            kotlin.test.assertTrue(clash.busy, "busy must be true while user is actively dragging")
            clash.endReorder()
            assertFalse(clash.busy)

            // 2) No-op reorder sends 0 requests
            clash.reorderNodes(ClashService.Claude, initialNodes)
            settle()
            assertEquals(0, mac.changes)

            // 3) Atomic reorder (move US-3 -> #1): optimistic display updates immediately, sends EXACTLY 1 PUT
            val reordered = listOf("US-3", "HK-1", "JP-2")
            clash.reorderNodes(ClashService.Claude, reordered)
            assertEquals(reordered, clash.displayNodes(ClashService.Claude))
            kotlin.test.assertTrue(clash.busy)
            settle()
            assertEquals(1, mac.changes, "whole-list drag reorder must issue exactly 1 PUT /clash/settings")
            mac.hold.complete(Unit)
            until { !clash.busy }
            assertEquals(reordered, mac.settings[ClashService.Claude].nodes)
            assertEquals(reordered, clash.displayNodes(ClashService.Claude))
            assertEquals(null, clash.error)

            // 4) Refused reorder (#2) rolls back optimistic display cleanly to server's authoritative order
            val rejectedOrder = listOf("JP-2", "US-3", "HK-1")
            clash.reorderNodes(ClashService.Claude, rejectedOrder)
            assertEquals(rejectedOrder, clash.displayNodes(ClashService.Claude))
            until { !clash.busy }
            assertEquals("refused 2", clash.error)
            assertEquals(reordered, clash.displayNodes(ClashService.Claude), "failed PUT must roll back optimistic order")
            assertEquals(reordered, mac.settings[ClashService.Claude].nodes)
        }
    }

    @Test
    fun reorderNodesReconcilesConcurrentRemovalAndBackToBackDropsAndDemoMode() {
        val mac = Keeping()
        mac.settings = mac.settings.with(ClashService.Openai, com.agentswitch.kit.api.ClashServiceNodes(listOf("A", "B", "C")))
        keeping(mac) { clash ->
            // Queue remove("B") (held at change #1), then reorder with stale snapshot containing "B":
            // "B" must NEVER be resurrected when reconciled inside turn.withLock!
            clash.removeNode(ClashService.Openai, "B")
            clash.reorderNodes(ClashService.Openai, listOf("C", "B", "A"))
            settle()
            assertEquals(1, mac.changes)
            mac.hold.complete(Unit)
            until { !clash.busy }
            assertEquals(listOf("C", "A"), mac.settings[ClashService.Openai].nodes)
            assertEquals(listOf("C", "A"), clash.displayNodes(ClashService.Openai))
        }

        // Back-to-back reorders: second optimistic order stays visible until second PUT completes
        val mac2 = Keeping()
        mac2.settings = mac2.settings.with(ClashService.Grok, com.agentswitch.kit.api.ClashServiceNodes(listOf("N1", "N2", "N3")))
        keeping(mac2) { clash ->
            clash.reorderNodes(ClashService.Grok, listOf("N3", "N1", "N2"))
            clash.reorderNodes(ClashService.Grok, listOf("N2", "N3", "N1"))
            assertEquals(listOf("N2", "N3", "N1"), clash.displayNodes(ClashService.Grok))
            mac2.hold.complete(Unit)
            until { !clash.busy }
            assertEquals(listOf("N2", "N3", "N1"), mac2.settings[ClashService.Grok].nodes)
            assertEquals(listOf("N2", "N3", "N1"), clash.displayNodes(ClashService.Grok))
        }

        // Demo mode (api == null) updates view immediately without network
        runBlocking {
            val demoModel = ClashModel(this, api = null, failed = {}, demo = true)
            demoModel.load()
            val before = demoModel.displayNodes(ClashService.Claude)
            kotlin.test.assertTrue(before.size >= 2)
            val flipped = before.reversed()
            demoModel.reorderNodes(ClashService.Claude, flipped)
            assertEquals(flipped, demoModel.displayNodes(ClashService.Claude))
        }
    }
}
