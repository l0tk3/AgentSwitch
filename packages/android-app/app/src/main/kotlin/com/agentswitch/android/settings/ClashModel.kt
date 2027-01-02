package com.agentswitch.android.settings

import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.agentswitch.android.demo.DemoData
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.ClashCheckRow
import com.agentswitch.kit.api.ClashService
import com.agentswitch.kit.api.ClashServiceNodes
import com.agentswitch.kit.api.ClashSettings
import com.agentswitch.kit.api.ClashTemplate
import com.agentswitch.kit.api.ClashText
import com.agentswitch.kit.api.ClashView
import com.agentswitch.kit.api.checkClash
import com.agentswitch.kit.api.clash
import com.agentswitch.kit.api.clashDelays
import com.agentswitch.kit.api.saveClash
import com.agentswitch.kit.api.selectClash
import com.agentswitch.kit.api.selectClashGroup
import com.agentswitch.kit.api.selectClashManual
import com.agentswitch.kit.api.setClashPhone
import com.agentswitch.kit.api.setClashTun
import com.agentswitch.kit.support.KitJson
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.builtins.ListSerializer

/** The sample Clash data (`DemoData`'s JSON) decoded into the kit's types. */
internal object ClashDemo {
    fun view(): ClashView = KitJson.decodeFromJsonElement(ClashView.serializer(), DemoData.clash)

    /** The same page after a setting was changed here (no Mac to keep it). */
    fun view(with: ClashSettings): ClashView =
        KitJson.decodeFromJsonElement(ClashView.serializer(), DemoData.clash(KitJson.encodeToJsonElement(ClashSettings.serializer(), with)))

    fun delays(): Map<ClashService, Map<String, Int?>> =
        ClashService.entries.associateWith { DemoData.clashDelays[it.rawValue] ?: emptyMap() }

    fun checked(): List<ClashCheckRow> = KitJson.decodeFromJsonElement(ListSerializer(ClashCheckRow.serializer()), DemoData.clashChecked)
}

/**
 * What the Clash page has read and is doing (docs/clash-v0.md §9): one of these per page, handed to the pages behind
 * it (a service's nodes, a template's text) so that they change the same thing. It reads the Mac again every now and
 * then while the page is in front (the iPhone pulls to refresh; here the page does it by itself, see [ClashScreen]).
 * [api] is null in the sample screens, which show sample data and whose actions only change what is shown.
 */
@Stable
class ClashModel(
    private val scope: CoroutineScope,
    val api: AgentSwitchAPI?,
    /** What went wrong goes to the app's own handling first (a lost pairing, a Mac that cannot be reached). */
    private val failed: (Throwable) -> Unit,
    private val demo: Boolean = false,
) {
    var view by mutableStateOf<ClashView?>(null)
        private set
    var loaded by mutableStateOf(false)
        private set
    var error by mutableStateOf<String?>(null)

    /** A call that fetches from the subscription service is under way. */
    var fetching by mutableStateOf(false)
        private set
    var delays by mutableStateOf<Map<ClashService, Map<String, Int?>>>(emptyMap())
        private set
    var testing by mutableStateOf<Set<ClashService>>(emptySet())
        private set
    var checked by mutableStateOf<List<ClashCheckRow>?>(null)
        private set
    var checking by mutableStateOf(false)
        private set

    /** How long every node took when all were tried, whatever they are used for; and that they are being tried. */
    var allDelays by mutableStateOf<Map<String, Int?>>(emptyMap())
        private set
    var testingAll by mutableStateOf(false)
        private set
    var togglingTun by mutableStateOf(false)
        private set
    var tunError by mutableStateOf<String?>(null)

    /** Something of the page's own is under way: a poll leaves it alone. */
    val busy: Boolean get() = fetching || testing.isNotEmpty() || testingAll || checking || togglingTun || writing > 0 || reorderCount > 0 || pendingOrders.isNotEmpty()

    /** The changes asked for, how many of them are not answered yet, and the one being sent. */
    private var sent = 0
    private var writing = 0
    private var reorderCount = 0
    private val turn = Mutex()

    /**
     * Optimistic node order per service while an atomic reorder `PUT /clash/settings` is in flight (#8597),
     * preventing drop-to-response flicker while rolling back automatically to server `view` on error.
     */
    private var pendingOrders by mutableStateOf<Map<ClashService, List<String>>>(emptyMap())
    private val pendingOrderTokens = mutableMapOf<ClashService, Long>()
    private var nextPendingToken = 0L

    /** Pause background polling while a user is actively dragging a priority row (#8597). */
    fun beginReorder() {
        reorderCount += 1
    }

    /** Resume background polling once the drag gesture ends, cancels, or leaves composition (#8597). */
    fun endReorder() {
        reorderCount = (reorderCount - 1).coerceAtLeast(0)
    }

    /** Current node priority list to display for [service], honoring any in-flight optimistic reorder. */
    fun displayNodes(service: ClashService): List<String> =
        pendingOrders[service] ?: view?.settings?.get(service)?.nodes ?: emptyList()

    /** How many failures were said: what goes well clears only those from before it was asked for. */
    private var said = 0

    private fun wentWell(since: Int) { if (said == since) error = null }

    /**
     * One change after another, in the order they were asked for: the next is sent when the one before it is answered,
     * so what the Mac answered last is what it has. [work] makes its request when its turn comes, from the [view] of
     * then; null: there was nothing to change.
     */
    private suspend fun write(work: suspend () -> ClashView?) {
        val heard = said
        sent += 1
        writing += 1
        try {
            turn.withLock { work()?.let { view = it } }
            wentWell(heard)
        } finally {
            writing -= 1
        }
    }

    /** The settings as they are when the turn comes, with one thing changed. */
    private suspend fun save(api: AgentSwitchAPI, edit: (ClashSettings) -> ClashSettings) = write {
        val now = view?.settings
        val next = now?.let(edit)
        if (next == null || next == now) null else api.saveClash(next)
    }

    suspend fun load() {
        val api = api
        if (api == null) {
            if (demo) {
                view = ClashDemo.view()
                delays = ClashDemo.delays()
                allDelays = delays[ClashService.Claude] ?: emptyMap()
                checked = ClashDemo.checked()
                loaded = true
            }
            return
        }
        // A change on its way, or sent while this was read: what it leaves is shown, not what was there before it.
        val before = sent
        val still = writing == 0 && pendingOrders.isEmpty() && reorderCount == 0
        val heard = said
        try {
            val now = api.clash()
            if (view == null || (still && sent == before && reorderCount == 0 && pendingOrders.isEmpty())) {
                view = now
                wentWell(heard)
            }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            if (view == null) say(e)
        }
        loaded = true
    }

    private fun launchSaying(work: suspend () -> Unit) {
        scope.launch {
            try {
                work()
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                say(e)
            }
        }
    }

    /** One call to the Mac; what it has afterwards is shown. */
    fun run(work: suspend (AgentSwitchAPI) -> ClashView) {
        val api = api ?: return
        launchSaying { write { work(api) } }
    }

    /** The same for a call that fetches from the subscription service: said to be under way meanwhile. */
    fun fetch(work: suspend (AgentSwitchAPI) -> ClashView) {
        val api = api ?: return
        if (fetching) return
        fetching = true
        scope.launch {
            try {
                write { work(api) }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                say(e)
            } finally {
                fetching = false
            }
        }
    }

    /**
     * One thing of the settings changed, kept by the Mac at once. [edit] is given the settings as they are when its
     * turn comes, which may be later than the press: it says what to change in them, not what they were on the screen.
     */
    fun change(edit: (ClashSettings) -> ClashSettings) {
        val api = api
        if (api == null) {
            if (demo) view?.settings?.let { view = ClashDemo.view(edit(it)) }
            return
        }
        launchSaying { save(api, edit) }
    }

    /** A service's chosen nodes changed, from those chosen when the turn comes (see [change]). */
    fun editNodes(service: ClashService, edit: (List<String>) -> List<String>) {
        clearPendingOrder(service)
        change { it.with(service, ClashServiceNodes(edit(it[service].nodes))) }
    }

    fun addNode(service: ClashService, node: String) = editNodes(service) { if (node in it) it else it + node }

    fun removeNode(service: ClashService, node: String) = editNodes(service) { nodes -> nodes.filter { it != node } }

    /** One place up (-1) or down (1) among the chosen. */
    fun moveNode(service: ClashService, node: String, by: Int) = editNodes(service) { nodes ->
        val to = nodes.indexOf(node) + by
        if (node !in nodes || to !in nodes.indices) nodes else (nodes - node).toMutableList().apply { add(to, node) }
    }

    /**
     * Atomically persist a drag-reordered priority list for [service] in ONE `PUT /clash/settings` request (#8597):
     * - Reconciles against the latest authoritative server list inside `turn.withLock` (never resurrects deleted
     *   nodes or drops concurrently added nodes).
     * - Skips the network call if the reconciled order equals the current order.
     * - Holds an optimistic preview while in flight and clears it on completion or failure (clean rollback on error).
     */
    fun reorderNodes(service: ClashService, desiredOrder: List<String>) {
        val current = displayNodes(service)
        val optimistic = ClashNodeReorder.reconcileOrder(current, desiredOrder)
        if (optimistic == current) return
        val api = api
        if (api == null) {
            if (demo) {
                view?.settings?.let { cur ->
                    val reconciled = ClashNodeReorder.reconcileOrder(cur[service].nodes, desiredOrder)
                    if (reconciled != cur[service].nodes) {
                        view = ClashDemo.view(cur.with(service, ClashServiceNodes(reconciled)))
                    }
                }
            }
            return
        }
        val token = ++nextPendingToken
        pendingOrderTokens[service] = token
        pendingOrders = pendingOrders + (service to optimistic)
        scope.launch {
            try {
                save(api) { settings ->
                    val live = settings[service].nodes
                    val reconciled = ClashNodeReorder.reconcileOrder(live, desiredOrder)
                    if (reconciled == live) settings else settings.with(service, ClashServiceNodes(reconciled))
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                say(e)
            } finally {
                if (pendingOrderTokens[service] == token) {
                    pendingOrderTokens.remove(service)
                    pendingOrders = pendingOrders - service
                }
            }
        }
    }

    private fun clearPendingOrder(service: ClashService) {
        if (service in pendingOrderTokens || service in pendingOrders) {
            pendingOrderTokens.remove(service)
            pendingOrders = pendingOrders - service
        }
    }

    fun select(service: ClashService, node: String?) = run { it.selectClash(service, node) }

    fun selectManual(node: String?) = run { it.selectClashManual(node) }

    fun selectGroup(group: String, choice: String) = run { it.selectClashGroup(group, choice) }

    fun setPhone(on: Boolean) = run { it.setClashPhone(on = on) }

    fun renewPhone() = run { it.setClashPhone(renew = true) }

    /** Toggle TUN mode live in the running Clash core (`POST /clash/tun`, v1.5.36); surfaces refusals inline. */
    fun setTun(on: Boolean) {
        val api = api
        if (api == null) {
            if (demo) {
                tunError = null
                view = view?.copy(tun = on)
            }
            return
        }
        if (togglingTun) return
        togglingTun = true
        tunError = null
        scope.launch {
            try {
                write { api.setClashTun(on) }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                failed(e)
                tunError = e.message ?: e.javaClass.simpleName
            } finally {
                togglingTun = false
            }
        }
    }

    fun test(service: ClashService, all: Boolean) {
        val api = api ?: return
        if (service in testing) return
        testing = testing + service
        val heard = said
        scope.launch {
            try {
                val tried = api.clashDelays(service, all)
                delays = delays + (service to ((delays[service] ?: emptyMap()) + tried))
                wentWell(heard)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                say(e)
            } finally {
                testing = testing - service
            }
        }
    }

    fun testAll() {
        val api = api ?: return
        if (testingAll) return
        testingAll = true
        val heard = said
        scope.launch {
            try {
                allDelays = api.clashDelays()
                wentWell(heard)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                say(e)
            } finally {
                testingAll = false
            }
        }
    }

    fun check() {
        val api = api ?: return
        if (checking) return
        checking = true
        val heard = said
        scope.launch {
            try {
                checked = api.checkClash()
                wentWell(heard)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                say(e)
            } finally {
                checking = false
            }
        }
    }

    /**
     * What was edited is kept — a rule template's own rules, or the DNS template's own text (`template` null); `text`
     * null: the built-in one again. What the Mac says is wrong with it is the answer (null when it was kept).
     */
    suspend fun keep(template: ClashTemplate?, text: String?): String? {
        val api = api
        if (api == null || view == null) return "还没有读到设置"
        return try {
            save(api) { settings ->
                if (template != null) {
                    settings.copy(templates = settings.templates.with(template, settings.templates[template].copy(rules = text?.let(ClashText::lines))))
                } else {
                    settings.copy(dns = settings.dns.copy(text = text))
                }
            }
            null
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            failed(e)
            e.message ?: e.javaClass.simpleName
        }
    }

    private fun say(e: Exception) {
        failed(e)
        said += 1
        error = e.message ?: e.javaClass.simpleName
    }
}
