package com.agentswitch.android.settings

import android.content.Context
import android.net.Uri
import android.provider.OpenableColumns
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextAlign
import com.agentswitch.android.design.deck
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.agentswitch.android.LocalAppModel
import com.agentswitch.android.demo.DemoData
import com.agentswitch.android.demo.LocalDemo
import com.agentswitch.android.design.BarWord
import com.agentswitch.android.design.BrailleSpinner
import com.agentswitch.android.design.FormRow
import com.agentswitch.android.design.FormSection
import com.agentswitch.android.design.LocalLook
import com.agentswitch.android.design.PlainField
import com.agentswitch.android.design.SectionLabel
import androidx.compose.ui.draw.clip
import com.agentswitch.android.design.Theme
import com.agentswitch.android.design.code
import com.agentswitch.android.design.lookShape
import com.agentswitch.android.design.mono
import com.agentswitch.android.design.plain
import com.agentswitch.android.rememberBack
import com.agentswitch.android.terminals.LookSymbol
import com.agentswitch.android.terminals.LookSymbolIcon
import com.agentswitch.kit.api.ClashGroup
import com.agentswitch.kit.api.ClashManual
import com.agentswitch.kit.api.ClashService
import com.agentswitch.kit.api.ClashTemplate
import com.agentswitch.kit.api.ClashText
import com.agentswitch.kit.api.ClashView
import com.agentswitch.kit.api.addClashSubscription
import com.agentswitch.kit.api.addClashSubscriptionVerge
import com.agentswitch.kit.api.clashDNS
import com.agentswitch.kit.api.clashTemplate
import com.agentswitch.kit.api.setClashSource
import com.agentswitch.kit.api.setClashSourceVerge
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.charset.CodingErrorAction

/** Compact single-line summary helpers for the unified Clash › Proxy Groups card (#5186, aligned 1:1 with iOS). */
internal object ClashGroupSummary {
    data class Row(val text: String, val warning: Boolean = false)

    fun manual(manual: ClashManual): Row = when {
        !manual.live -> Row("Not in Clash")
        manual.automatic -> Row(manual.autoNow?.let { "Automatic → $it" } ?: "Automatic")
        else -> Row(manual.now ?: "")
    }

    fun service(view: ClashView, service: ClashService): Row {
        val nodes = view.settings[service].nodes
        val state = view.state(service)
        if (nodes.isEmpty()) return Row("Default")
        if (state != null && nodes.all { it in state.missing }) return Row("Gone", warning = true)
        if (state == null || !state.live) return Row("Not in Clash")
        if (state.automatic) return Row(state.autoNow?.let { "Automatic → $it" } ?: "Automatic")
        return Row(state.now ?: "")
    }

    fun group(group: ClashGroup): Row = Row(group.now ?: "")
}

/**
 * Unified `Proxy Groups` card on Clash home (#5186): `Manual` → all `ClashService` entries → remaining live `Selector`
 * groups, every entry a compact single-line `NavRow` leading to its dedicated secondary picker screen.
 */
@Composable
internal fun ClashProxyGroupsSection(clash: ClashModel, view: ClashView) {
    val nav = com.agentswitch.android.LocalNav.current
    FormSection("Proxy Groups") {
        var first = true
        view.manual?.let { manual ->
            val summary = ClashGroupSummary.manual(manual)
            NavRow({ nav.push("clash:manual") { ClashManualScreen(clash) } }, first = first) {
                Text("Manual", color = Theme.ink, style = plain(16), maxLines = 1, overflow = TextOverflow.Ellipsis)
                Text(
                    summary.text,
                    Modifier.weight(1f),
                    color = if (summary.warning) Theme.waiting else Theme.secondaryInk,
                    style = mono(13),
                    textAlign = TextAlign.End,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
            first = false
        }
        for (service in ClashService.entries) {
            val summary = ClashGroupSummary.service(view, service)
            NavRow({ nav.push("clash:service:${service.rawValue}") { ClashServiceScreen(clash, service) } }, first = first) {
                Text(service.title, color = Theme.ink, style = plain(16), maxLines = 1, overflow = TextOverflow.Ellipsis)
                Text(
                    summary.text,
                    Modifier.weight(1f),
                    color = if (summary.warning) Theme.waiting else Theme.secondaryInk,
                    style = mono(13),
                    textAlign = TextAlign.End,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
            first = false
        }
        for (group in view.groups) {
            val summary = ClashGroupSummary.group(group)
            NavRow({ nav.push("clash:group:${group.name}") { ClashGroupScreen(clash, group.name) } }, first = first) {
                Text(group.name, color = Theme.ink, style = plain(16), maxLines = 1, overflow = TextOverflow.Ellipsis)
                Text(
                    summary.text,
                    Modifier.weight(1f),
                    color = Theme.secondaryInk,
                    style = mono(13),
                    textAlign = TextAlign.End,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
            first = false
        }
    }
}

/**
 * Dedicated picker for AgentSwitch's `Manual` group (#5186, aligned 1:1 with iOS): `Automatic` radio row, searchable
 * node list when `>8` items, and top-bar `Test All`.
 */
@Composable
internal fun ClashManualScreen(clash: ClashModel) {
    var query by remember { mutableStateOf("") }
    val view = clash.view
    val manual = view?.manual
    val nodes = manual?.nodes ?: emptyList()
    val asked = query.trim()
    val shown = remember(nodes, asked) {
        if (asked.isEmpty()) nodes else nodes.filter { it.contains(asked, ignoreCase = true) }
    }

    ProxyPage(
        "Manual", "Clash",
        trailing = {
            if (clash.testingAll) BrailleSpinner(Modifier.padding(horizontal = 12.dp))
            else BarWord("Test All", { clash.testAll() }, enabled = view?.running == true && manual?.live == true)
        },
    ) {
        if (manual == null || !manual.live) {
            FormSection {
                FormNote(
                    if (view?.running == true) "${view.clientName} 还没用上 AgentSwitch 的 Manual 分组：在 Clash 客户端里更新一次 AgentSwitch 订阅后就能在这里选"
                    else "${view?.clientName ?: "Clash 客户端"} 没有在运行",
                    color = Theme.waiting,
                    first = true,
                )
            }
        } else {
            FormSection {
                ServiceRow(
                    "Automatic",
                    manual.autoNow?.let { "→ $it" } ?: "",
                    chosen = manual.automatic,
                    gone = false,
                    first = true,
                ) { clash.selectManual(null) }
            }
            if (nodes.size > 8) {
                SearchField(query, { query = it })
            }
            FormSection(ClashText.nodes(shown.size)) {
                if (shown.isEmpty()) {
                    FormNote(if (nodes.isEmpty()) "No Nodes" else "No Matches", Theme.secondaryInk, first = true)
                } else {
                    shown.forEachIndexed { i, node ->
                        ServiceRow(
                            node,
                            ClashText.delay(clash.allDelays, node),
                            chosen = manual.now == node,
                            gone = false,
                            first = i == 0,
                        ) { clash.selectManual(node) }
                    }
                }
            }
        }
    }
}

/**
 * Dedicated screen for one `ClashService` (`Claude`, `OpenAI`, `Grok`, `Antigravity`; #5186, aligned 1:1 with iOS):
 * top warning when all chosen nodes are gone or guidance when none chosen, `Automatic` + chosen nodes (radio select,
 * swipe-to-remove, delay, `Gone` badge), `Manage Nodes` link to [ClashNodesScreen], and top-bar `Test`.
 */
@Composable
internal fun ClashServiceScreen(clash: ClashModel, service: ClashService) {
    val nav = com.agentswitch.android.LocalNav.current
    val view = clash.view
    val state = view?.state(service)
    val nodes = clash.displayNodes(service)
    val delays = clash.delays[service] ?: emptyMap()
    val testing = service in clash.testing
    val allGone = nodes.isNotEmpty() && state != null && nodes.all { it in state.missing }
    val dragState = rememberClashDragReorderState(clash, service)

    ProxyPage(
        service.title, "Clash",
        scrollEnabled = !dragState.isDragging,
        trailing = {
            if (testing) BrailleSpinner(Modifier.padding(horizontal = 12.dp))
            else BarWord("Test", { clash.test(service, all = false) }, enabled = !testing && nodes.isNotEmpty() && view?.running == true)
        },
    ) {
        if (allGone) {
            FormSection {
                FormNote(
                    "选的节点在现在这个订阅里都没有了（标着 Gone），此服务流量将被拒绝，请在 Manage Nodes 里重新选择；用不着的向左滑拿掉",
                    Theme.waiting,
                    first = true,
                )
            }
        } else if (nodes.isEmpty()) {
            FormSection {
                FormNote(
                    "没有选节点：${service.title} 的流量照订阅里原有的规则走，在 Manage Nodes 里选几个",
                    Theme.secondaryInk,
                    first = true,
                )
            }
        }
        FormSection(
            footer = if (nodes.size > 1) "拖动右侧手柄调整优先级（#1 最高），Automatic 会按从上到下优先使用第一个可用节点" else null,
        ) {
            var first = true
            if (state != null && state.live && nodes.isNotEmpty()) {
                ServiceRow(
                    "Automatic",
                    state.autoNow?.let { "→ $it" } ?: "",
                    chosen = state.automatic,
                    gone = false,
                    first = true,
                ) { if (!dragState.isDragging) clash.select(service, null) }
                first = false
            }
            if (nodes.isNotEmpty()) {
                ClashDraggableNodesColumn(
                    nodes = nodes,
                    dragState = dragState,
                    firstSectionRow = first,
                    swipeToDelete = true,
                    onMoveBy = { node, by -> clash.moveNode(service, node, by) },
                    onRemove = { node -> clash.removeNode(service, node) },
                ) { node, index, isFirst, isDragged, _, dragHandle ->
                    val chosen = if (state != null && state.live) state.now == node else null
                    val gone = state?.missing?.contains(node) ?: false
                    val delay = ClashText.delay(delays, node)
                    FormRow(
                        first = isFirst,
                        onClick = if (chosen == null || gone || dragState.isDragging) null else ({ clash.select(service, node) }),
                    ) {
                        if (chosen != null) ChoiceMark(chosen, box = false)
                        ClashPriorityBadge(index = index, active = isDragged)
                        Text(node, Modifier.weight(1f), color = Theme.ink, style = plain(16), maxLines = 1, overflow = TextOverflow.Ellipsis)
                        if (gone) Text("Gone", color = Theme.waiting, style = mono(12))
                        if (delay.isNotEmpty()) {
                            Text(delay, color = if (delay == "Timeout") Theme.waiting else Theme.secondaryInk, style = mono(12), maxLines = 1)
                        }
                        dragHandle()
                    }
                }
            }
            NavRow(
                { if (!dragState.isDragging) nav.push("clash:nodes:${service.rawValue}") { ClashNodesScreen(clash, service) } },
                first = first && nodes.isEmpty(),
            ) {
                Text("Manage Nodes", color = Theme.ink, style = plain(16), maxLines = 1)
                Text(
                    if (nodes.isEmpty()) "None" else "${nodes.size}",
                    Modifier.weight(1f),
                    color = Theme.secondaryInk,
                    style = mono(13),
                    textAlign = TextAlign.End,
                    maxLines = 1,
                )
            }
        }
    }
}

/**
 * One way out: its mark (a ring, or `< >` / `<x>`; none while the core has no such group yet), its name, and what
 * there is to say of it on the right.
 */
@Composable
private fun ServiceRow(title: String, detail: String, chosen: Boolean?, gone: Boolean, first: Boolean, pick: () -> Unit) {
    FormRow(first = first, onClick = if (chosen == null || gone) null else pick) {
        if (chosen != null) ChoiceMark(chosen, box = false)
        Text(title, Modifier.weight(1f), color = Theme.ink, style = plain(16), maxLines = 1, overflow = TextOverflow.Ellipsis)
        if (gone) Text("Gone", color = Theme.waiting, style = mono(12))
        Text(detail, color = if (detail == "Timeout") Theme.waiting else Theme.secondaryInk, style = mono(12), maxLines = 1)
    }
}

/** Pick one member of a live `Selector` group, with search when there are more than 8 choices and `Test All` delays. */
@Composable
internal fun ClashGroupScreen(clash: ClashModel, name: String) {
    var query by remember { mutableStateOf("") }
    val view = clash.view
    val group = view?.groups?.firstOrNull { it.name == name }
    val members = group?.members ?: emptyList()
    val asked = query.trim()
    val shown = remember(members, asked) {
        if (asked.isEmpty()) members else members.filter { it.contains(asked, ignoreCase = true) }
    }

    ProxyPage(
        name, "Clash",
        trailing = {
            if (clash.testingAll) BrailleSpinner(Modifier.padding(horizontal = 12.dp))
            else BarWord("Test All", { clash.testAll() }, enabled = view?.running == true)
        },
    ) {
        if (members.size > 8) {
            SearchField(query, { query = it })
        }
        FormSection {
            if (group == null) {
                FormNote("这个分组当前不在运行中的内核里", Theme.waiting, first = true)
            } else if (shown.isEmpty()) {
                FormNote(if (members.isEmpty()) "No Choices" else "No Matches", Theme.secondaryInk, first = true)
            } else {
                shown.forEachIndexed { i, choice ->
                    ServiceRow(
                        choice,
                        ClashText.delay(clash.allDelays, choice),
                        chosen = group.now == choice,
                        gone = false,
                        first = i == 0,
                    ) { clash.selectGroup(group.name, choice) }
                }
            }
        }
    }
}

/**
 * A service's nodes: the ones chosen, in their order (moved with the arrows in `Edit`), and every node of the
 * subscription to take in or leave out with a tap. `Test All` says how long each takes.
 */
@Composable
internal fun ClashNodesScreen(clash: ClashModel, service: ClashService) {
    var query by remember { mutableStateOf("") }
    var editing by remember { mutableStateOf(false) }
    val view = clash.view
    val chosen = clash.displayNodes(service)
    val delays = clash.delays[service] ?: emptyMap()
    val asked = query.trim()
    val all = (view?.nodes ?: emptyList()).let { nodes -> if (asked.isEmpty()) nodes else nodes.filter { it.contains(asked, ignoreCase = true) } }
    val testing = service in clash.testing
    val showEdit = chosen.size > 1 || editing
    val dragState = rememberClashDragReorderState(clash, service)

    ProxyPage(
        "${service.title} Nodes", service.title,
        scrollEnabled = !dragState.isDragging,
        trailing = {
            if (testing) BrailleSpinner(Modifier.padding(horizontal = 12.dp)) else BarWord("Test All", { clash.test(service, all = true) }, enabled = view?.running == true)
        },
    ) {
        SearchField(query, { query = it })
        if (chosen.isNotEmpty()) {
            // The iPhone's bar holds `Edit` beside `Test All`; here the two would crowd the title, so it sits by the group's label.
            ChosenGroup(showEdit, editing, { if (!dragState.isDragging) editing = !editing }, chosen.size > 1) {
                ClashDraggableNodesColumn(
                    nodes = chosen,
                    dragState = dragState,
                    firstSectionRow = true,
                    swipeToDelete = !editing,
                    onMoveBy = { node, by -> clash.moveNode(service, node, by) },
                    onRemove = { node -> clash.removeNode(service, node) },
                ) { node, index, isFirst, isDragged, _, dragHandle ->
                    val delay = ClashText.delay(delays, node)
                    val total = if (dragState.isDragging) dragState.previewOrder.size else chosen.size
                    FormRow(first = isFirst) {
                        ClashPriorityBadge(index = index, active = isDragged)
                        Text(node, Modifier.weight(1f), color = Theme.ink, style = plain(16), maxLines = 1, overflow = TextOverflow.Ellipsis)
                        if (view?.state(service)?.missing?.contains(node) == true) Text("Gone", color = Theme.waiting, style = mono(12))
                        if (!editing && delay.isNotEmpty()) {
                            Text(delay, color = if (delay == "Timeout") Theme.waiting else Theme.secondaryInk, style = mono(12), maxLines = 1)
                        }
                        if (editing) {
                            EditGlyph("↑", "上移", enabled = index > 0 && !dragState.isDragging) { clash.moveNode(service, node, -1) }
                            EditGlyph("↓", "下移", enabled = index < total - 1 && !dragState.isDragging) { clash.moveNode(service, node, 1) }
                            EditGlyph("×", "移除", enabled = !dragState.isDragging) { clash.removeNode(service, node) }
                        }
                        dragHandle()
                    }
                }
            }
        }
        FormSection("All Nodes") {
            all.forEachIndexed { i, node ->
                val on = node in chosen
                val delay = ClashText.delay(delays, node)
                FormRow(
                    first = i == 0,
                    onClick = if (dragState.isDragging) null else ({ if (on) clash.removeNode(service, node) else clash.addNode(service, node) }),
                ) {
                    ChoiceMark(on, box = true)
                    Text(node, Modifier.weight(1f), color = Theme.ink, style = plain(16), maxLines = 1, overflow = TextOverflow.Ellipsis)
                    Text(delay, color = if (delay == "Timeout") Theme.waiting else Theme.secondaryInk, style = mono(12), maxLines = 1)
                }
            }
        }
    }
}

/** A `FormSection` labelled `Chosen`, with `Edit` / `Done` at the right of its label. */
@Composable
private fun ChosenGroup(
    showEdit: Boolean,
    editing: Boolean,
    toggle: () -> Unit,
    canReorder: Boolean,
    content: @Composable androidx.compose.foundation.layout.ColumnScope.() -> Unit,
) {
    androidx.compose.foundation.layout.Column(Modifier.fillMaxWidth().padding(top = 8.dp)) {
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            SectionLabel("Chosen", Modifier.padding(start = 16.dp))
            Spacer(Modifier.weight(1f))
            if (showEdit) BarWord(if (editing) "Done" else "Edit", toggle)
        }
        val classic = com.agentswitch.android.design.LocalLook.current.isClassic
        androidx.compose.foundation.layout.Column(
            if (classic) Modifier.fillMaxWidth().clip(androidx.compose.foundation.shape.RoundedCornerShape(12.dp)).background(Theme.panel)
            else Modifier.fillMaxWidth().deck(),
            content = content,
        )
        Text(
            if (canReorder) "拖动右侧手柄调整优先级（#1 最高），从上到下用第一个连得上的" else "从上到下，用第一个连得上的",
            Modifier.padding(start = 16.dp, end = 16.dp, top = 7.dp),
            color = Theme.secondaryInk,
            style = plain(13),
        )
    }
}

@Composable
private fun EditGlyph(glyph: String, label: String, enabled: Boolean, onClick: () -> Unit) {
    Text(
        glyph,
        Modifier.clickable(enabled, onClickLabel = label, role = Role.Button, onClick = onClick).padding(horizontal = 8.dp, vertical = 4.dp),
        color = if (enabled) Theme.ink else Theme.inkDim, style = mono(15),
    )
}

/** The search field under the bar (the iPhone's `searchable`): a magnifier, the words, a clear mark. */
@Composable
internal fun SearchField(query: String, onChange: (String) -> Unit) {
    Row(
        Modifier.fillMaxWidth().padding(top = 6.dp).background(Theme.raised, lookShape(10.dp)).padding(horizontal = 10.dp, vertical = 10.dp),
        horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically,
    ) {
        if (com.agentswitch.android.design.LocalLook.current.isClassic) LookSymbolIcon(LookSymbol.Magnifier, side = 16.dp, color = Theme.secondaryInk)
        else com.agentswitch.android.design.PixelIconView(com.agentswitch.kit.design.PixelIcon.searchInline, tier = com.agentswitch.kit.design.PixelIcon.Tier.Inline, color = Theme.secondaryInk)
        PlainField(query, onChange, Modifier.weight(1f), placeholder = "Search", style = plain(16))
        if (query.isNotEmpty()) Text("×", Modifier.clickable(role = Role.Button, onClickLabel = "clear") { onChange("") }.padding(horizontal = 6.dp), color = Theme.secondaryInk, style = mono(15))
    }
}

/**
 * A template's text, edited: a rule template's rules, a line each (docs/clash-v0.md §7.7), or the DNS template's text
 * (§7.8, `template` null). What the Mac says is wrong with it is shown; the page stays open on it.
 */
@Composable
internal fun ClashTextScreen(clash: ClashModel, template: ClashTemplate?) {
    val model = LocalAppModel.current
    val demo = LocalDemo.current
    val nav = com.agentswitch.android.LocalNav.current
    var text by remember { mutableStateOf("") }
    var initial by remember { mutableStateOf("") }
    var custom by remember { mutableStateOf(false) }
    var loaded by remember { mutableStateOf(false) }
    var saving by remember { mutableStateOf(false) }
    var problem by remember { mutableStateOf<String?>(null) }

    val help = when (template) {
        ClashTemplate.Domestic -> "一行一条规则，写成“类型,内容”，例如 DOMAIN-SUFFIX,cn 或 PROCESS-NAME,WeChat；不写去向（这里的都直连），空行和 # 开头的行不算"
        ClashTemplate.Block -> "一行一条规则，写成“类型,内容”，例如 DOMAIN-SUFFIX,doubleclick.net；不写去向（这里的都拦截），空行和 # 开头的行不算"
        null -> "这是订阅里 dns: 下面的整段内容（YAML，不含 dns: 这一行），打开开关后它会替换掉订阅自带的那一段，改完要等 Clash 客户端重新取一次订阅才生效"
    }

    LaunchedEffect(Unit) {
        if (loaded) return@LaunchedEffect
        val api = clash.api
        if (api == null) {
            if (demo) {
                text = DemoData.clashRules
                initial = text
                loaded = true
            }
            return@LaunchedEffect
        }
        try {
            if (template != null) {
                val rules = api.clashTemplate(template)
                text = rules.rules.joinToString("\n")
                custom = rules.custom
            } else {
                val dns = api.clashDNS()
                text = dns.text
                custom = dns.custom
            }
            initial = text
            loaded = true
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            problem = e.message ?: e.javaClass.simpleName
        }
    }

    fun keep(edited: String?) {
        saving = true
        val asked = model.api
        val leave = nav.leaveLater { model.isCurrent(asked) }
        model.scope.launch {
            problem = clash.keep(template, edited)
            saving = false
            if (problem == null) leave()
        }
    }

    ProxyPage(
        template?.title ?: "DNS", "Clash",
        trailing = { if (saving) BrailleSpinner(Modifier.padding(end = 12.dp)) else BarWord("Save", { keep(text) }, enabled = loaded && text != initial) },
    ) {
        problem?.let { FormSection { FormNote(it, Theme.failed, first = true) } }
        FormSection {
            BasicTextField(
                text, { text = it }, Modifier.fillMaxWidth().heightIn(min = 320.dp),
                textStyle = code(13).copy(color = Theme.ink), cursorBrush = SolidColor(Theme.signal),
                keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.None, autoCorrectEnabled = false),
                decorationBox = { inner -> androidx.compose.foundation.layout.Box(Modifier.padding(16.dp)) { inner() } },
            )
        }
        if (custom) {
            FormSection {
                FormButton("Use Built-In", { keep(null) }, first = true, enabled = !saving, destructive = true)
            }
        }
    }
}

/** Bilingual (EN / 中文) v3 copy for Clash Integration's `How It Works` sheet (v1.5.36). */
internal object ClashHowItWorksCopy {
    data class Item(val title: String, val body: String)
    data class Section(val heading: String, val items: List<Item>)
    data class Content(val title: String, val sections: List<Section>)

    val en = Content(
        title = "How It Works",
        sections = listOf(
            Section(
                heading = "How It Works",
                items = listOf(
                    Item(
                        "Your Clash client runs the engine",
                        "Your Clash / Mihomo client (such as Clash Verge, Mihomo Party, FlClash, etc.) hosts the mihomo core and macOS TUN privileges. AgentSwitch never runs a second proxy core.",
                    ),
                    Item(
                        "AgentSwitch controls your routing",
                        "Your subscriptions stay in AgentSwitch, which compiles isolated AI routing groups (Claude, OpenAI, Grok, Antigravity), serves a local-only (127.0.0.1) profile URL to your Clash client, and talks directly to the running mihomo core via its local controller API.",
                    ),
                ),
            ),
            Section(
                heading = "Good to Know",
                items = listOf(
                    Item(
                        "Manage daily routing here",
                        "Switching nodes, testing delays, reloading rules (Apply at Once), and toggling TUN Mode take effect in the running mihomo core immediately — just leave your Clash client running quietly in the background.",
                    ),
                    Item(
                        "Your Clash client's window may look out of sync",
                        "Live core changes don't update your Clash client's own cached UI or saved preferences. Refresh the AgentSwitch profile in your Clash client to sync its view; restarting the client restores its own saved TUN default.",
                    ),
                    Item(
                        "TUN toggle requires system privileges",
                        "Switching TUN Mode from AgentSwitch requires your Clash client's privileged helper / Service Mode (or TUN permissions) to be enabled so macOS allows managing the virtual network interface.",
                    ),
                    Item(
                        "Strict region isolation for AI services",
                        "AI service groups reject unsupported UDP instead of falling back to Manual (browsers automatically fall back to TCP), preventing accidental IP or region leaks.",
                    ),
                ),
            ),
        ),
    )

    val zh = Content(
        title = "原理与使用说明",
        sections = listOf(
            Section(
                heading = "工作原理",
                items = listOf(
                    Item(
                        "你的 Clash 客户端负责运行内核",
                        "Clash / Mihomo 客户端（如 Clash Verge、Mihomo Party、FlClash 等）负责托管 mihomo 内核与 macOS TUN 系统权限。AgentSwitch 不会另起第二个代理内核。",
                    ),
                    Item(
                        "AgentSwitch 负责接管分流与调度",
                        "你的机场订阅保存在 AgentSwitch 中；它负责编译按服务隔离的 AI 代理组（Claude、OpenAI、Grok、Antigravity），通过仅限本机访问（127.0.0.1）的订阅地址提供给 Clash 客户端，并直接通过本机控制接口与运行中的 mihomo 内核通信。",
                    ),
                ),
            ),
            Section(
                heading = "使用注意事项",
                items = listOf(
                    Item(
                        "日常操作都在这里完成",
                        "切换节点、测延迟、立即重载规则（Apply at Once）以及开关 TUN 模式都会实时生效于运行中的 mihomo 内核——平时让 Clash 客户端安静在后台运行即可。",
                    ),
                    Item(
                        "Clash 客户端自身界面可能显得“不同步”",
                        "对运行中内核的实时改动不会写回 Clash 客户端自己的缓存界面或偏好文件。如需让客户端界面同步最新分组，在 Clash 客户端里刷新一下 AgentSwitch 订阅即可；重启 Clash 客户端会恢复它自己保存的默认 TUN 状态。",
                    ),
                    Item(
                        "开关 TUN 模式需要系统权限",
                        "在 AgentSwitch 中直接开关 TUN 模式，需要先在 Clash 客户端里启用系统权限 / Service Mode，允许 macOS 管理虚拟网卡。",
                    ),
                    Item(
                        "AI 服务启用严格区域隔离",
                        "AI 代理组遇到节点不支持的 UDP 流量会直接拒绝，而不是回退到 Manual（浏览器等客户端会自动回退 TCP），避免意外走错出口 IP 或触发区域风控。",
                    ),
                ),
            ),
        ),
    )
}

/** Bilingual (`EN | 中文`, defaulting to `EN`) sheet explaining how AgentSwitch + Clash core cooperate (v1.5.36). */
@Composable
internal fun ClashHowItWorksSheet() {
    val back = rememberBack()
    var lang by remember { mutableStateOf(0) }
    val content = if (lang == 0) ClashHowItWorksCopy.en else ClashHowItWorksCopy.zh

    ProxyPage(content.title, "", leading = { BarWord("Done", back) }) {
        Segmented(
            labels = listOf("EN", "中文"),
            selected = lang,
            onSelect = { lang = it },
            modifier = Modifier.padding(top = 6.dp, bottom = 2.dp),
        )
        for (section in content.sections) {
            FormSection(section.heading) {
                section.items.forEachIndexed { index, item ->
                    FormRow(first = index == 0) {
                        Column(
                            Modifier.fillMaxWidth().padding(vertical = 2.dp),
                            verticalArrangement = Arrangement.spacedBy(4.dp),
                        ) {
                            Text(
                                item.title,
                                color = Theme.ink,
                                style = plain(15, androidx.compose.ui.text.font.FontWeight.SemiBold),
                            )
                            Text(
                                item.body,
                                color = Theme.secondaryInk,
                                style = plain(14),
                            )
                        }
                    }
                }
            }
        }
    }
}

/** Where the subscription comes from: a link pasted in, one of Clash Verge's own subscriptions, or a file. */
@Composable
internal fun ClashSourceSheet(clash: ClashModel) {
    val model = LocalAppModel.current
    val context = LocalContext.current
    val back = rememberBack()
    var link by remember { mutableStateOf("") }
    var problem by remember { mutableStateOf<String?>(null) }
    val typed = link.trim()
    // The Mac keeps several subscriptions (§10): this one is added; else it takes the place of the one there is.
    val several = clash.view?.keepsSeveral ?: false

    fun use(work: suspend (com.agentswitch.kit.api.AgentSwitchAPI) -> ClashView) {
        clash.fetch(work)
        back()
    }

    val picker = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri ->
        if (uri != null) {
            model.scope.launch {
                val read = withContext(Dispatchers.IO) { readYaml(context, uri) }
                if (read == null) problem = "读不了这个文件，或者它超过 8 MB、不是文本" else use { if (several) it.addClashSubscription(yaml = read.first, name = read.second) else it.setClashSource(yaml = read.first, name = read.second) }
            }
        }
    }

    ProxyPage("Subscription", "", leading = { BarWord("Cancel", back) }) {
        problem?.let { FormSection { FormNote(it, Theme.failed, first = true) } }
        FormSection(
            "Link",
        ) {
            FormRow(first = true) {
                PlainField(
                    link, { link = it }, Modifier.weight(1f), placeholder = "https://…", style = code(13), singleLine = false,
                    keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.None, autoCorrectEnabled = false, keyboardType = KeyboardType.Uri),
                )
            }
            FormButton(if (several) "Add Link" else "Use Link", { use { if (several) it.addClashSubscription(link = typed) else it.setClashSource(link = typed) } }, enabled = typed.length >= 8)
        }
        val profiles = clash.view?.profiles ?: emptyList()
        if (profiles.isNotEmpty()) {
            FormSection("From Clash Verge") {
                profiles.forEachIndexed { i, profile ->
                    FormRow(first = i == 0, onClick = { use { if (several) it.addClashSubscriptionVerge(profile.uid) else it.setClashSourceVerge(profile.uid) } }) {
                        Text(profile.name, Modifier.weight(1f), color = Theme.ink, style = plain(16), maxLines = 1, overflow = TextOverflow.Ellipsis)
                        Text(profile.type, color = Theme.secondaryInk, style = mono(12), maxLines = 1)
                    }
                }
            }
        }
        FormSection {
            FormButton("Choose File…", { picker.launch(arrayOf("*/*")) }, first = true)
        }
    }
}

/** A picked file's text and name; null when it cannot be read, is over 8 MB, is not UTF-8 text, or is empty. */
private fun readYaml(context: Context, uri: Uri): Pair<String, String>? {
    val limit = 8_000_000
    val bytes = try {
        context.contentResolver.openInputStream(uri)?.use { input ->
            val out = ByteArrayOutputStream()
            val buffer = ByteArray(64 * 1024)
            while (true) {
                val n = input.read(buffer)
                if (n < 0) break
                out.write(buffer, 0, n)
                if (out.size() > limit) return null
            }
            out.toByteArray()
        }
    } catch (e: Exception) {
        null
    } ?: return null
    val yaml = try {
        Charsets.UTF_8.newDecoder().onMalformedInput(CodingErrorAction.REPORT).onUnmappableCharacter(CodingErrorAction.REPORT).decode(ByteBuffer.wrap(bytes)).toString()
    } catch (e: Exception) {
        return null
    }
    if (yaml.isEmpty()) return null
    val name = try {
        context.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { if (it.moveToFirst()) it.getString(0) else null }
    } catch (e: Exception) {
        null
    } ?: uri.lastPathSegment ?: "clash.yaml"
    return yaml to name
}
