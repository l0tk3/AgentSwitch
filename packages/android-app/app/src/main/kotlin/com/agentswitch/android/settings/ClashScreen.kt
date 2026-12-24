package com.agentswitch.android.settings

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.ui.Alignment
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.relocation.BringIntoViewRequester
import androidx.compose.foundation.relocation.bringIntoViewRequester
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.layout.boundsInRoot
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
import com.agentswitch.android.LocalAppModel
import com.agentswitch.android.LocalNav
import com.agentswitch.android.components.ErrorText
import com.agentswitch.android.demo.LocalDemo
import com.agentswitch.android.demo.LocalDemoScreen
import com.agentswitch.android.design.BrailleSpinner
import com.agentswitch.android.design.FormRow
import com.agentswitch.android.design.FormSection
import com.agentswitch.android.design.LocalLook
import com.agentswitch.android.design.PixelBox
import com.agentswitch.android.design.PixelBoxEffect
import com.agentswitch.android.design.PlainField
import com.agentswitch.android.design.Theme
import com.agentswitch.android.design.code
import com.agentswitch.android.design.mono
import com.agentswitch.android.design.plain
import com.agentswitch.android.terminals.LookGlyph
import com.agentswitch.android.terminals.LookSymbol
import com.agentswitch.android.terminals.relativeTime
import com.agentswitch.kit.api.ClashService
import com.agentswitch.kit.api.ClashSettings
import com.agentswitch.kit.api.ClashTemplate
import com.agentswitch.kit.api.ClashText
import com.agentswitch.kit.api.ClashView
import com.agentswitch.kit.api.removeClashSource
import com.agentswitch.kit.api.updateClash
import kotlinx.coroutines.delay

/**
 * Settings › Proxies › Clash (docs/clash-v0.md §9): the Mac's Clash page on the phone — what was found of Clash Verge,
 * the subscription worked from, the nodes for Claude and for OpenAI with what each group uses now, the rule templates
 * and DNS, the addresses that go direct, and the routing check. The one thing that stays on the Mac is adding
 * AgentSwitch's subscription to Clash Verge. A page: push it with [openClash].
 *
 * The iPhone pulls the page down to read it again; here it reads again by itself every 15 s while it is in front
 * and nothing of its own is under way.
 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
fun ClashScreen() {
    val model = LocalAppModel.current
    val nav = LocalNav.current
    val demo = LocalDemo.current
    val screen = LocalDemoScreen.current
    val api = model.api
    val clash = remember(api) { ClashModel(model.scope, api, { model.handle(it, api) }, demo) }
    var confirmRemove by remember { mutableStateOf(false) }
    val scroll = rememberScrollState()
    val directAnchor = remember { BringIntoViewRequester() }
    val coreAnchor = remember { BringIntoViewRequester() }
    val checkAnchor = remember { BringIntoViewRequester() }
    val adding = { nav.present("clash:source") { ClashSourceSheet(clash) } }
    val openHelp = { nav.present("clash:help") { ClashHowItWorksSheet() } }

    LaunchedEffect(clash) {
        clash.load()
        // The demo screens of this page: a part of it in view, or one of the pages behind it open.
        if (demo) {
            delay(300)
            when (screen) {
                "clashmanual" -> nav.push("clash:manual") { ClashManualScreen(clash) }
                "clashservice" -> nav.push("clash:service:claude") { ClashServiceScreen(clash, ClashService.Claude) }
                "clashrules" -> directAnchor.bringIntoView()
                "clashcore" -> coreAnchor.bringIntoView()
                "clashcheck" -> checkAnchor.bringIntoView()
                "clashhelp" -> openHelp()
                "clashnodes" -> nav.push("clash:nodes:claude") { ClashNodesScreen(clash, ClashService.Claude) }
                "clashtext" -> nav.push("clash:text:domestic") { ClashTextScreen(clash, ClashTemplate.Domestic) }
                "clashsource" -> adding()
                "clashsubscription" -> clash.view?.subscriptions?.firstOrNull()?.let { s -> nav.push("clash:sub:${s.id}") { ClashSubscriptionScreen(clash, s.id) } }
                "clashallnodes" -> nav.push("clash:all") { ClashAllNodesScreen(clash) }
            }
        }
    }
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    LaunchedEffect(clash, lifecycle) {
        if (api == null) return@LaunchedEffect
        lifecycle.repeatOnLifecycle(Lifecycle.State.RESUMED) {
            while (true) {
                delay(15_000)
                if (!clash.busy) clash.load()
            }
        }
    }
    PixelBoxEffect(confirmRemove, { confirmRemove = false }) {
        val label = clash.view?.clientName ?: "Clash 客户端"
        PixelBox(
            head = "移除这个订阅？", tone = PixelBox.Tone.Red,
            message = "$label 会继续用它上次取到的那一份，直到你在那里切走或删掉 AgentSwitch 订阅",
            actions = listOf(PixelBox.Action("Remove", PixelBox.Action.Role.Destructive) { clash.run { it.removeClashSource() } }),
        )
    }

    ProxyPage(
        "Clash",
        "Settings",
        scroll = scroll,
        trailing = {
            if (clash.fetching) BrailleSpinner(Modifier.padding(end = 6.dp))
            ClashHelpButton(openHelp)
        },
    ) {
        clash.error?.let { message ->
            FormSection { FormRow(first = true) { ErrorText(message, { clash.error = null }, Modifier.weight(1f)) } }
        }
        val view = clash.view
        if (view != null) {
            StatusSection(view)
            // A Mac that keeps several subscriptions (§10) lists them; one that does not has its one, as before.
            if (view.keepsSeveral) SubscriptionsSection(clash, view, adding) else SubscriptionSection(clash, view, adding = adding, remove = { confirmRemove = true })
            if (view.source != null) {
                ClashProxyGroupsSection(clash, view)
                RulesSection(clash, view)
                DirectSection(clash, view, directAnchor)
                DeliverySection(clash, view, coreAnchor)
                view.phone?.let { PhoneSection(clash, it, model.connection.endpoint) }
                RoutingSection(clash, view, checkAnchor)
            }
        } else if (clash.loaded) {
            FormSection { FormNote("这台 Mac 上的 AgentSwitch 还不能从手机管理 Clash：在 Mac 上更新 AgentSwitch", first = true) }
        }
    }
}

@Composable
private fun ClashHelpButton(onClick: () -> Unit) {
    val classic = LocalLook.current.isClassic
    Box(
        Modifier
            .heightIn(min = 44.dp)
            .width(40.dp)
            .semantics { contentDescription = "How It Works" }
            .clickable(role = Role.Button, onClickLabel = "How It Works", onClick = onClick),
        contentAlignment = Alignment.Center,
    ) {
        if (classic) {
            Box(
                Modifier.size(22.dp).border(1.5.dp, Theme.signal, CircleShape),
                contentAlignment = Alignment.Center,
            ) {
                Text("?", color = Theme.signal, style = plain(13, FontWeight.SemiBold), maxLines = 1)
            }
        } else {
            Text("[?]", color = Theme.ink, style = mono(13, FontWeight.SemiBold), maxLines = 1)
        }
    }
}

// MARK: Clash client status

@Composable
private fun StatusSection(view: ClashView) {
    FormSection("Status") {
        ValueRow(
            view.clientName, view.word, first = true,
            color = if (!view.found || !view.running) Theme.failed else if (view.todo.isEmpty()) Theme.done else Theme.waiting,
        )
        view.version?.let { ValueRow("Core", it) }
        view.tun?.let { ValueRow("TUN", if (it) "On" else "Off", color = if (it) Theme.secondaryInk else Theme.waiting) }
        for (todo in view.todo) FormNote(todo, Theme.waiting)
    }
}

// MARK: the subscription

@Composable
private fun SubscriptionSection(clash: ClashModel, view: ClashView, adding: () -> Unit, remove: () -> Unit) {
    val source = view.source
    FormSection(
        "Subscription",
        footer = if (source == null) null else "换一个订阅会忘掉为 Claude 和 OpenAI 选过的节点",
    ) {
        if (source != null) {
            ValueRow("From", ClashText.origin(source), first = true)
            ValueRow("Nodes", "${source.nodes}")
            source.traffic?.let { ValueRow("Traffic", ClashText.traffic(it)) }
            ValueRow("Updated", relativeTime(source.updatedAt))
            source.error?.let { FormNote("上次更新没有成功，用的还是之前那一份：$it", Theme.waiting) }
            for (provider in source.providers.filter { it.error != null }) FormNote("节点集 ${provider.name} 没有取到：${provider.error ?: ""}", Theme.waiting)
            AutoUpdateRow(view.settings.autoUpdateHours) { hours -> clash.change { it.copy(autoUpdateHours = hours) } }
            FormButton("Update Now", { clash.fetch { it.updateClash() } }, enabled = !clash.fetching && !(source.kind != "link" && source.providers.isEmpty()))
            FormButton("Replace…", adding, enabled = !clash.fetching)
            FormButton("Remove", remove, enabled = !clash.fetching, destructive = true)
        } else {
            FormButton("Add Subscription…", adding, first = true, enabled = !clash.fetching)
        }
    }
}

/** Every subscription a row that opens it, one to add another, and the table of all their nodes (§10). */
@Composable
private fun SubscriptionsSection(clash: ClashModel, view: ClashView, adding: () -> Unit) {
    val nav = LocalNav.current
    val subscriptions = view.subscriptions ?: emptyList()
    FormSection("Subscriptions") {
        subscriptions.forEachIndexed { i, one ->
            NavRow({ nav.push("clash:sub:${one.id}") { ClashSubscriptionScreen(clash, one.id) } }, first = i == 0) {
                Text(one.name, Modifier.weight(1f), color = Theme.ink, style = plain(16), maxLines = 1, overflow = TextOverflow.Ellipsis)
                Text(if (one.error == null) ClashText.nodes(one.nodes) else "Not Updated", color = if (one.error == null) Theme.secondaryInk else Theme.waiting, style = mono(13), maxLines = 1)
            }
        }
        FormButton("Add Subscription…", adding, first = subscriptions.isEmpty(), enabled = !clash.fetching)
        val table = view.table ?: emptyList()
        if (table.isNotEmpty()) NavRow({ nav.push("clash:all") { ClashAllNodesScreen(clash) } }) {
            Text("All Nodes", color = Theme.ink, style = plain(16), maxLines = 1)
            Text(ClashText.nodeCount(table.size, table.count { it.off }), Modifier.weight(1f), color = Theme.secondaryInk, style = mono(13), textAlign = TextAlign.End, maxLines = 1)
        }
    }
}

@Composable
internal fun AutoUpdateRow(hours: Int, choose: (Int) -> Unit) =
    MenuRow("Auto Update", ClashText.interval(hours), ClashSettings.updateHours.map { h -> ClashText.interval(h) to { choose(h) } })

/** The iPhone's menu `Picker`: what is chosen at the right, a tap opens the choices by the row. */
@Composable
internal fun MenuRow(label: String, value: String, choices: List<Pair<String, () -> Unit>>, first: Boolean = false) {
    var bounds by remember { mutableStateOf(Rect.Zero) }
    var menu by remember { mutableStateOf<Rect?>(null) }
    PixelBoxEffect(menu, { menu = null }) { anchor ->
        PixelBox(cancel = null, anchor = anchor, actions = choices.map { (word, run) -> PixelBox.Action(word, run = run) })
    }
    FormRow(Modifier.onGloballyPositioned { bounds = it.boundsInRoot() }, first = first, onClick = { menu = bounds }) {
        Text(label, color = Theme.ink, style = plain(16), maxLines = 1)
        Text(value, Modifier.weight(1f), color = Theme.secondaryInk, style = mono(13), textAlign = TextAlign.End, maxLines = 1, overflow = TextOverflow.Ellipsis)
        LookGlyph("▾", LookSymbol.ChevronDown, color = Theme.secondaryInk, size = 13)
    }
}

// MARK: Clash core delivery

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun DeliverySection(clash: ClashModel, view: ClashView, anchor: BringIntoViewRequester) {
    FormSection(
        "Clash Core",
        footer = "订阅有改动时由 AgentSwitch 直接让内核载入，不等 Clash Core 每小时来取",
        modifier = Modifier.bringIntoViewRequester(anchor),
    ) {
        SwitchRow(
            "TUN Mode",
            view.tun == true,
            { on -> clash.setTun(on) },
            first = true,
            enabled = view.running && !clash.togglingTun,
            busy = clash.togglingTun,
        )
        clash.tunError?.takeIf { it.isNotEmpty() }?.let { FormNote(it, Theme.waiting) }
        view.fetchedAt?.let { ValueRow("Last Fetched", relativeTime(it)) }
        SwitchRow(
            "Apply Changes at Once",
            view.settings.applyNow,
            { on -> clash.change { it.copy(applyNow = on) } },
        )
        view.applyProblem?.takeIf { it.isNotEmpty() }?.let { FormNote(it, Theme.waiting) }
    }
}

// MARK: rules and DNS

@Composable
private fun RulesSection(clash: ClashModel, view: ClashView) {
    val nav = LocalNav.current
    val settings = view.settings
    FormSection(
        "Rules",
    ) {
        // With several subscriptions the groups and rules are AgentSwitch's alone (§10): on, and not to be turned off.
        SwitchRow("Only My Rules", view.ownRules, { on -> clash.change { it.copy(ownRules = on) } }, first = true, enabled = view.together != true)
        for (template in ClashTemplate.entries) {
            // The domestic template is on while only these rules are: without it everything at home goes by Manual.
            val held = template == ClashTemplate.Domestic && view.ownRules
            SwitchRow(
                template.title, held || settings.templates[template].on,
                { on -> clash.change { it.copy(templates = it.templates.with(template, it.templates[template].copy(on = on))) } },
                enabled = !held,
            )
            NavRow({ nav.push("clash:text:${template.rawValue}") { ClashTextScreen(clash, template) } }) {
                Text("Edit", color = Theme.ink, style = plain(16), maxLines = 1)
                Text(detail(view, template), Modifier.weight(1f), color = Theme.secondaryInk, style = mono(13), textAlign = TextAlign.End, maxLines = 1)
            }
        }
        SwitchRow("DNS", settings.dns.on, { on -> clash.change { it.copy(dns = it.dns.copy(on = on)) } })
        NavRow({ nav.push("clash:text:dns") { ClashTextScreen(clash, null) } }) {
            Text("Edit", color = Theme.ink, style = plain(16), maxLines = 1)
            Text(if (view.dns.custom) "Edited" else "Template", Modifier.weight(1f), color = Theme.secondaryInk, style = mono(13), textAlign = TextAlign.End, maxLines = 1)
        }
        if (view.dns.on && view.dns.overridden) FormNote("${view.clientName} 自己的“DNS 覆写”开着：内核用的是它那一份，这里的 DNS 不起作用", Theme.waiting)
        val group = view.defaultGroup
        if (group != null && !view.ownRules) {
            SwitchRow("Rename $group to Manual", settings.renameDefault, { on -> clash.change { it.copy(renameDefault = on) } })
        }
    }
}

private fun detail(view: ClashView, template: ClashTemplate): String {
    val state = view.state(template) ?: return ""
    return ClashText.rules(state.count) + (if (state.custom) " · Edited" else "")
}

// MARK: go direct

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun DirectSection(clash: ClashModel, view: ClashView, anchor: BringIntoViewRequester) {
    var newDirect by remember { mutableStateOf("") }
    val add = {
        val address = newDirect.trim()
        if (address.isNotEmpty()) {
            clash.change { if (address in it.direct) it else it.copy(direct = it.direct + address) }
            newDirect = ""
        }
    }
    FormSection("Go Direct") {
        view.settings.direct.forEachIndexed { i, address ->
            SwipeRow({ clash.change { it.copy(direct = it.direct - address) } }) {
                FormRow(first = i == 0) { Text(address, color = Theme.ink, style = code(14), maxLines = 1) }
            }
        }
        FormRow(Modifier.bringIntoViewRequester(anchor), first = view.settings.direct.isEmpty()) {
            PlainField(
                newDirect, { newDirect = it }, Modifier.weight(1f), placeholder = "host or IP", style = code(14),
                keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.None, autoCorrectEnabled = false, keyboardType = KeyboardType.Uri, imeAction = ImeAction.Done),
                keyboardActions = KeyboardActions(onDone = { add() }),
            )
            Text(
                "Add", if (newDirect.trim().isEmpty()) Modifier else Modifier.clickable(role = Role.Button, onClick = add).padding(vertical = 8.dp), color = if (newDirect.trim().isEmpty()) Theme.inkDim else Theme.ink,
                style = plain(16), maxLines = 1,
            )
        }
    }
}

// MARK: this phone's own Clash

/**
 * The subscription for phones' own Clash or Stash (docs/clash-v0.md §12): toggled on/off, link rotated, or opened
 * directly in Clash at the Mac's LAN / Tailscale address (copied when no `clash://` handler is installed).
 */
@Composable
private fun PhoneSection(
    clash: ClashModel,
    phone: com.agentswitch.kit.api.ClashPhone,
    endpoint: com.agentswitch.kit.api.APIEndpoint?,
) {
    val context = androidx.compose.ui.platform.LocalContext.current
    var confirmRenew by remember { mutableStateOf(false) }
    var showOthers by remember { mutableStateOf(false) }
    var copiedUrl by remember { mutableStateOf<String?>(null) }
    LaunchedEffect(copiedUrl) {
        if (copiedUrl != null) {
            delay(1500)
            copiedUrl = null
        }
    }
    val openLink: (com.agentswitch.kit.api.ClashPhone.Link) -> Unit = { link ->
        try {
            context.startActivity(
                android.content.Intent(android.content.Intent.ACTION_VIEW, android.net.Uri.parse(link.install))
                    .addFlags(android.content.Intent.FLAG_ACTIVITY_NEW_TASK),
            )
        } catch (_: Exception) {
            val board = context.getSystemService(android.content.ClipboardManager::class.java)
            board?.setPrimaryClip(android.content.ClipData.newPlainText("AgentSwitch", link.url))
            clash.error = "没有找到能打开 clash:// 链接的 app，订阅地址已复制，可在 Clash 里粘贴导入"
        }
    }
    val copyLink: (com.agentswitch.kit.api.ClashPhone.Link) -> Unit = { link ->
        val board = context.getSystemService(android.content.ClipboardManager::class.java)
        board?.setPrimaryClip(android.content.ClipData.newPlainText("AgentSwitch", link.url))
        copiedUrl = link.url
    }
    PixelBoxEffect(confirmRenew, { confirmRenew = false }) {
        PixelBox(
            head = "New Link", tone = PixelBox.Tone.Red,
            message = "原来的链接立即失效，已导入的手机需要重新导入",
            actions = listOf(PixelBox.Action("New Link", PixelBox.Action.Role.Destructive) { clash.renewPhone() }),
        )
    }
    val primary = phone.preferredLink(endpoint)
    val others = phone.otherLinks(endpoint)
    FormSection("Phones") {
        SwitchRow("Serve to Stash and Clash", phone.on, { on -> clash.setPhone(on) }, first = true)
        phone.problem?.let { FormNote(it, color = Theme.waiting) }
        if (phone.on) {
            if (primary != null) {
                FormRow(
                    onClick = { openLink(primary) },
                    onLongClick = { copyLink(primary) },
                ) {
                    Text("Add to Clash", color = Theme.ink, style = plain(16), maxLines = 1)
                    Text(
                        if (copiedUrl == primary.url) "Copied" else primary.title,
                        Modifier.weight(1f),
                        color = if (copiedUrl == primary.url) Theme.done else Theme.secondaryInk,
                        style = mono(13),
                        textAlign = TextAlign.End,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }
            if (others.isNotEmpty()) {
                FormRow(onClick = { showOthers = !showOthers }) {
                    Text("Other Addresses", color = Theme.secondaryInk, style = plain(15), maxLines = 1)
                    Text(
                        "${others.size}",
                        Modifier.weight(1f),
                        color = Theme.secondaryInk,
                        style = mono(13),
                        textAlign = TextAlign.End,
                        maxLines = 1,
                    )
                    LookGlyph(
                        if (showOthers) "▴" else "▾",
                        if (showOthers) LookSymbol.ChevronUp else LookSymbol.ChevronDown,
                        color = Theme.secondaryInk,
                        size = 13,
                    )
                }
                if (showOthers) {
                    for (link in others) {
                        FormRow(
                            onClick = { openLink(link) },
                            onLongClick = { copyLink(link) },
                        ) {
                            Text(link.title, color = Theme.ink, style = plain(15), maxLines = 1)
                            Text(
                                if (copiedUrl == link.url) "Copied" else (link.host ?: link.url),
                                Modifier.weight(1f),
                                color = if (copiedUrl == link.url) Theme.done else Theme.secondaryInk,
                                style = code(12),
                                textAlign = TextAlign.End,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                    }
                }
            }
            if (phone.listening) {
                FormButton("New Link…", { confirmRenew = true })
            }
        }
    }
}

// MARK: the routing check

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun RoutingSection(clash: ClashModel, view: ClashView, anchor: BringIntoViewRequester) {
    FormSection("Routing Check") {
        val rows = clash.checked ?: emptyList()
        rows.forEachIndexed { i, row ->
            FormRow(first = i == 0) {
                Column(Modifier.weight(1f).padding(vertical = 2.dp), verticalArrangement = Arrangement.spacedBy(3.dp)) {
                    androidx.compose.foundation.layout.Row {
                        Text(row.title, color = Theme.ink, style = plain(16), maxLines = 1)
                        Spacer(Modifier.weight(1f))
                        row.ok?.let { Text(if (it) "OK" else "Wrong", color = if (it) Theme.done else Theme.failed, style = mono(12)) }
                    }
                    Text(row.host, color = Theme.secondaryInk, style = code(12))
                    Text(row.route, color = Theme.secondaryInk, style = plain(13))
                    row.seen?.let { Text(it, color = Theme.secondaryInk, style = mono(12)) }
                    row.problem?.let { Text(it, color = Theme.failed, style = plain(13)) }
                }
            }
        }
        FormRow(Modifier.bringIntoViewRequester(anchor), first = rows.isEmpty(), onClick = if (clash.checking || !view.running) null else ({ clash.check() })) {
            Text(if (clash.checked == null) "Run Check" else "Run Again", color = if (clash.checking || !view.running) Theme.inkDim else Theme.ink, style = plain(16), maxLines = 1)
            Spacer(Modifier.weight(1f))
            if (clash.checking) BrailleSpinner()
        }
    }
}
