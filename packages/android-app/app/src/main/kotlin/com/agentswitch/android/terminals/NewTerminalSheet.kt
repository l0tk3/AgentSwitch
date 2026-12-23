package com.agentswitch.android.terminals

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsPressedAsState
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.ime
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.union
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.foundation.relocation.BringIntoViewRequester
import androidx.compose.foundation.relocation.bringIntoViewRequester
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.boundsInRoot
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.agentswitch.android.LocalAppModel
import com.agentswitch.android.LocalSettings
import com.agentswitch.android.demo.LocalDemoScreen
import com.agentswitch.android.design.BarWord
import com.agentswitch.android.design.BlockCaret
import com.agentswitch.android.design.BrailleSpinner
import com.agentswitch.android.design.LocalLook
import com.agentswitch.android.design.HairRule
import com.agentswitch.android.design.NavBar
import com.agentswitch.android.design.PixelBox
import com.agentswitch.android.design.PixelBoxEffect
import com.agentswitch.android.design.PixelSprite
import com.agentswitch.android.design.PlainField
import com.agentswitch.android.design.SectionLabel
import com.agentswitch.android.design.SquareButton
import com.agentswitch.android.design.Theme
import com.agentswitch.android.design.Wordmark
import com.agentswitch.android.design.code
import com.agentswitch.android.design.dithered
import com.agentswitch.android.design.glitch
import com.agentswitch.android.design.grounded
import com.agentswitch.android.design.framed
import com.agentswitch.android.design.lookWord
import com.agentswitch.android.design.mono
import com.agentswitch.android.design.plain
import com.agentswitch.android.rememberBack
import com.agentswitch.kit.api.NewSessionTrust
import com.agentswitch.kit.api.NewTerminalRequest
import com.agentswitch.kit.api.TerminalDaybreak
import com.agentswitch.kit.api.TerminalInfo
import com.agentswitch.kit.api.createTerminal
import com.agentswitch.kit.design.PixelArt
import com.agentswitch.kit.feed.EffortDisplay
import com.agentswitch.kit.support.PathDisplay
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/** The agents a phone starts (no Shell here), in the order of the tiles: id and name. */
val newTerminalAgents: List<Pair<String, String>> = listOf(
    "claude-code" to "Claude Code", "codex" to "Codex", "opencode" to "OpenCode", "pi" to "pi", "grok" to "Grok",
    "agy" to "Antigravity",
)

/** `< >` is one of several (§7.2.6). */
val newTerminalModes: List<Pair<String, String>> = listOf("manual" to "Ask Each", "auto" to "Auto", "bypass" to "Bypass")

/** What bypass leaves in force, said before it is chosen (here and when a bypass session is continued). */
const val bypassNote = "agent 的任何操作都不再询问你，包括删除文件和执行命令。仍然生效的：凭据网关（密钥不可读）。"

/** A value kept on this phone across starts (the iPhone's `@AppStorage`): read once, written through at once. */
private class Kept(private val key: String, default: String, private val write: (String, String) -> Unit, read: (String) -> String?) {
    var value by mutableStateOf(read(key) ?: default)
        private set

    fun set(next: String) {
        value = next
        write(key, next)
    }
}

/**
 * `New` in the Terminals tab (docs/terminal-v0.md §1): the wordmark resolving out of glyph noise as it opens, then an
 * agent (its pixel mark and name; one not installed on the Mac is dithered and cannot be picked; the one picked
 * glitches once), its model (default = the agent's own), the folder (a prompt with a block caret: typed, or one used
 * before), and how it asks (`< > Ask Each` `<x> Auto` `< > Bypass`, bypass confirmed first in a pixel box). The page it
 * opens takes the size. A sheet: present it with `LocalNav`; `started` is given the new terminal once the sheet is gone.
 */
@Composable
fun NewTerminalSheet(started: (TerminalInfo) -> Unit) = NewTerminalSheet(started, forRoom = null)

/**
 * The same sheet for a session a channel will seat (New Room, Add Sessions; the Mac's, user #504): `forRoom` is given
 * what was chosen instead of a terminal being started, and the session runs with permissions bypassed, as one an admin
 * brings in — so how it asks is not offered.
 */
@Composable
fun NewTerminalSheet(started: (TerminalInfo) -> Unit, forRoom: ((NewTerminalRequest) -> Unit)?) {
    val model = LocalAppModel.current
    val settings = LocalSettings.current
    val back = rememberBack()
    val scope = rememberCoroutineScope()
    val look = LocalLook.current
    val classic = look.isClassic
    val store = model.terminals
    // The Mac it was opened on: a tap that comes after a switch starts nothing on the other (review #4473).
    val opened = remember { model.session }
    val agentKept = remember { Kept("terminal.agent", "claude-code", settings::putString, settings::string) }
    val modeKept = remember { Kept("terminal.mode", "manual", settings::putString, settings::string) }
    // The Mac's the sheet was opened on (lead #4448).
    val folderKept = remember {
        val mac = model.profile?.fingerprint
        val folders = TerminalFolders(settings::string, settings::putString)
        Kept("", "", { _, folder -> folders.keep(folder, mac) }, { folders.folder(mac) })
    }
    val agent = agentKept.value
    val mode = modeKept.value
    val folder = folderKept.value
    // The profile chosen this time, by its id; "": the one the Mac offers (the one last chosen).
    var profileId by remember { mutableStateOf("") }
    var modelId by remember { mutableStateOf("") }
    // How hard it thinks: one of the levels the chosen model takes, or "" for the agent's own default.
    var effortId by remember { mutableStateOf("") }
    var starting by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    val trust = remember { FolderTrust() }
    val trustBox = trust.box(agent, folder)
    LaunchedEffect(agent, folder.trim(), model.api) {
        val asked = model.api ?: return@LaunchedEffect
        trust.askSoon(asked, agent, folder) { model.session == opened && model.api === asked }
    }
    var confirmBypass by remember { mutableStateOf(false) }
    var showMissing by remember { mutableStateOf(false) }
    var modelMenu by remember { mutableStateOf<Rect?>(null) }
    var olderMenu by remember { mutableStateOf<Rect?>(null) }
    var profileMenu by remember { mutableStateOf<Rect?>(null) }

    val list = store.list
    val installed = list?.agents?.toSet() ?: emptySet()
    val choices = store.profiles[agent]?.takeIf { it.several }
    val chosenProfile = choices?.let { c -> (c.profiles.firstOrNull { it.id == profileId } ?: c.offered)?.id }
    // Even with Default alone (e.g. defaultKey configured), resolve its id (`"default"`) to hit `profileModels`.
    val activeProfileId = chosenProfile ?: store.profiles[agent]?.offered?.id ?: "default"
    val keyModels = list?.profileModelList(agent, activeProfileId)
    // API-key profile's probed models take precedence (bypassing Daybreak); otherwise the agent's own list.
    val models = keyModels?.models ?: TerminalDaybreak.offered(list?.models?.get(agent) ?: emptyList(), list?.daybreak?.get(agent))
    // The levels the chosen model takes (none chosen: the agent's default model's).
    val levels = EffortDisplay.levels(list, agent, modelId, activeProfileId)
    val defaultLabel = (if (keyModels != null) keyModels.default else list?.defaults?.get(agent))?.let { "Default · $it" } ?: "Default"

    LaunchedEffect(Unit) {
        if (folder.isEmpty()) store.recentFolders.firstOrNull()?.let { folderKept.set(PathDisplay.short(it)) }
        if (agent !in installed) newTerminalAgents.firstOrNull { it.first in installed }?.let { agentKept.set(it.first) }
        if (newTerminalModes.none { it.first == mode }) modeKept.set("manual")
    }
    // The bypass question, as the sample screen shows it (two seconds after the sheet is up).
    val demoScreen = LocalDemoScreen.current
    LaunchedEffect(demoScreen) {
        if (demoScreen == "newterminalbypass") {
            delay(2000)
            confirmBypass = true
        }
    }

    fun pickAgent(id: String) {
        if (agentKept.value == id) return
        agentKept.set(id)
        profileId = ""
        modelId = ""
        effortId = ""
    }

    fun pickModel(id: String) {
        modelId = id
        // Another model may not take the level chosen: then its own default.
        effortId = EffortDisplay.kept(effortId, EffortDisplay.levels(store.list, agent, id, activeProfileId))
    }

    fun start() {
        // Tapped twice before it is drawn again: one is started (review #4618).
        if (starting || model.session != opened) return
        val trusted = (trust.go(agent, folder, agentKept.value, folderKept.value) ?: return).trust
        forRoom?.let { take ->
            starting = true
            take(NewTerminalRequest(harness = agent, cwd = folder.trim(), model = modelId.ifEmpty { null }, effort = effortId.ifEmpty { null }, mode = "bypass", profile = chosenProfile, trust = trusted))
            back()
            return
        }
        val api = model.api ?: return
        // As it was when Start was tapped: what is changed before the request goes is not of this one (review #4584).
        val request = NewTerminalRequest(
            harness = agent, cwd = folder.trim(), model = modelId.ifEmpty { null },
            effort = effortId.ifEmpty { null }, mode = modeKept.value, profile = chosenProfile, trust = trusted,
        )
        starting = true
        scope.launch {
            try {
                // Another Mac chosen before this ran: nothing is started on the one before.
                if (model.session != opened || !model.isCurrent(api)) return@launch
                val terminal = api.createTerminal(request)
                // Started on the Mac it was asked of; another one shown meanwhile lists no terminal of it.
                if (!model.isCurrent(api)) return@launch
                back()
                started(terminal)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                error = e.message ?: e.javaClass.simpleName
            } finally {
                starting = false
            }
        }
    }

    PixelBoxEffect(confirmBypass, onDismiss = { confirmBypass = false }) {
        PixelBox(
            head = "Bypass", tone = PixelBox.Tone.Amber, message = "跳过全部权限确认？$bypassNote",
            actions = listOf(PixelBox.Action("Use Bypass", PixelBox.Action.Role.Primary) { modeKept.set("bypass") }),
        )
    }
    PixelBoxEffect(modelMenu, onDismiss = { modelMenu = null }) { at ->
        val actions = mutableListOf(PixelBox.Action(defaultLabel) { pickModel("") })
        for (m in models.filter { !it.older }) actions.add(PixelBox.Action(m.name) { pickModel(m.id) })
        if (models.any { it.older }) actions.add(PixelBox.Action("Older ›") { olderMenu = at })
        PixelBox(cancel = null, actions = actions, anchor = at, width = 260.dp)
    }
    PixelBoxEffect(olderMenu, onDismiss = { olderMenu = null }) { at ->
        PixelBox(cancel = null, actions = models.filter { it.older }.map { m -> PixelBox.Action(m.name) { pickModel(m.id) } }, anchor = at, width = 260.dp)
    }
    PixelBoxEffect(profileMenu, onDismiss = { profileMenu = null }) { at ->
        PixelBox(
            cancel = null, anchor = at, width = 300.dp,
            actions = choices?.profiles?.map { p ->
                PixelBox.Action("${p.name} — ${p.who}") {
                    if (profileId != p.id) { profileId = p.id; modelId = ""; effortId = "" }
                }
            } ?: emptyList(),
        )
    }

    Column(
        Modifier.fillMaxSize().background(Theme.base).windowInsetsPadding(WindowInsets.ime.union(WindowInsets.navigationBars)),
    ) {
        NavBar(if (forRoom != null) "New Session" else "New Terminal", leading = { BarWord("Cancel", back) })
        val installedAgents = remember(installed) { newTerminalAgents.filter { it.first in installed } }
        val missingAgents = remember(installed) { newTerminalAgents.filter { it.first !in installed } }
        val shownAgents = if (installedAgents.isNotEmpty()) installedAgents else newTerminalAgents
        Column(
            Modifier.weight(1f).fillMaxWidth().verticalScroll(rememberScrollState()).padding(Theme.Space.l),
            verticalArrangement = Arrangement.spacedBy(Theme.Space.l),
        ) {
            Column(verticalArrangement = Arrangement.spacedBy(Theme.Space.s)) {
                SectionLabel("Agent")
                // Two to a row, installed agents first; uninstalled agents tucked behind a toggle so the sheet stays compact.
                Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                    for (pair in shownAgents.chunked(2)) {
                        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(10.dp), verticalAlignment = Alignment.CenterVertically) {
                            for ((id, name) in pair) {
                                AgentTile(id, name, on = agent == id, installed = id in installed, Modifier.weight(1f)) { pickAgent(id) }
                            }
                            if (pair.size == 1) Box(Modifier.weight(1f))
                        }
                    }
                    if (installedAgents.isNotEmpty() && missingAgents.isNotEmpty()) {
                        Row(
                            Modifier.fillMaxWidth().heightIn(min = 40.dp)
                                .clickable(role = Role.Button) { showMissing = !showMissing }
                                .padding(vertical = 6.dp),
                            horizontalArrangement = Arrangement.spacedBy(6.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            Text(
                                if (showMissing) "Hide Not Installed" else "Not Installed (${missingAgents.size})",
                                color = Theme.secondaryInk,
                                style = if (classic) plain(13) else mono(12),
                            )
                            LookGlyph(if (showMissing) "▴" else "▾", if (showMissing) LookSymbol.ChevronUp else LookSymbol.ChevronDown, color = Theme.secondaryInk, size = 12)
                        }
                        if (showMissing) {
                            for (pair in missingAgents.chunked(2)) {
                                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(10.dp), verticalAlignment = Alignment.CenterVertically) {
                                    for ((id, name) in pair) {
                                        AgentTile(id, name, on = false, installed = false, Modifier.weight(1f)) {}
                                    }
                                    if (pair.size == 1) Box(Modifier.weight(1f))
                                }
                            }
                        }
                    }
                }
            }
            // Whose sign-in it runs under, where the agent has more than the Mac's own (docs/profiles-v0.md §3.3).
            if (choices != null) {
                val picked = choices.profiles.firstOrNull { it.id == profileId } ?: choices.offered
                Column(verticalArrangement = Arrangement.spacedBy(Theme.Space.s)) {
                    SectionLabel("Profile")
                    Dropdown(onOpen = { profileMenu = it }) {
                        picked?.color?.let { ProfileDot(it) }
                        Text(picked?.name ?: "Default", color = Theme.ink, style = mono(14), maxLines = 1)
                        Text(picked?.who ?: "", Modifier.weight(1f), color = Theme.secondaryInk, style = mono(12), maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
                    }
                }
            }
            Column(verticalArrangement = Arrangement.spacedBy(Theme.Space.s)) {
                SectionLabel("Model")
                // The agent's own list: its current models, then those a newer one superseded under `Older`.
                Dropdown(enabled = models.isNotEmpty(), onOpen = { modelMenu = it }) {
                    Text(models.firstOrNull { it.id == modelId }?.name ?: defaultLabel, Modifier.weight(1f), color = Theme.ink, style = mono(14), maxLines = 1, overflow = TextOverflow.Ellipsis)
                }
            }
            // How hard it thinks, under the agent's own word for it and with the levels the chosen model takes
            // (terminal-v0 §1 思考强度). Not shown where there is nothing to choose: a model with no levels, or
            // OpenCode before a model is chosen (a variant is a model's).
            if (levels.isNotEmpty()) {
                // On a line, the model's stops lowest first; none chosen is the model's own default (the knob resting
                // there hollow), and `Default` puts a choice back.
                EffortPicker(
                    levels = levels, level = effortId.ifEmpty { null }, fallback = EffortDisplay.defaultLevel(list, agent, modelId, activeProfileId),
                    choose = { effortId = it }, reset = { effortId = "" },
                ) { SectionLabel(EffortDisplay.word(agent)) }
            }
            Column(verticalArrangement = Arrangement.spacedBy(Theme.Space.s)) {
                SectionLabel("Folder")
                FolderPrompt(folder, { folderKept.set(it) }, code(14), classic)
                if (trustBox != NewSessionTrust.Box.Hidden) TrustLine(trustBox, trust.ticked) { trust.ticked = it }
                for (f in store.recentFolders.map { PathDisplay.short(it) }) {
                    val active = folder == f
                    Row(
                        Modifier.fillMaxWidth().heightIn(min = 44.dp)
                            .clickable(role = Role.Button) { folderKept.set(f) }
                            .padding(horizontal = 4.dp, vertical = 10.dp),
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        if (classic) LookSymbolIcon(LookSymbol.Folder, side = 14.dp, color = if (active) Theme.signal else Theme.inkDim)
                        else Text(if (active) "▸" else "·", color = if (active) Theme.signal else Theme.inkDim, style = mono(13))
                        Text(
                            f, Modifier.weight(1f),
                            color = if (active) Theme.ink else Theme.secondaryInk,
                            style = code(13), maxLines = 1, overflow = TextOverflow.MiddleEllipsis,
                        )
                    }
                }
            }
            if (forRoom == null) Column(verticalArrangement = Arrangement.spacedBy(Theme.Space.s)) {
                SectionLabel("Permissions")
                // One of three: `< >` / `<x>`; a segmented control's look in the classic one.
                val pick = { id: String -> if (id == "bypass" && mode != "bypass") confirmBypass = true else modeKept.set(id) }
                if (classic) Row(Modifier.fillMaxWidth().grounded(Theme.raised, 10.dp).padding(2.dp)) {
                    for ((id, name) in newTerminalModes) {
                        val on = mode == id
                        Text(
                            name, Modifier.weight(1f).clickable(role = Role.RadioButton) { pick(id) }
                                .background(if (on) Theme.panel else Color.Transparent, RoundedCornerShape(8.dp)).padding(vertical = 7.dp),
                            color = if (on) Theme.ink else Theme.secondaryInk, style = plain(14, if (on) FontWeight.SemiBold else FontWeight.Normal),
                            textAlign = TextAlign.Center, maxLines = 1,
                        )
                    }
                } else androidx.compose.foundation.layout.FlowRow(
                    // With large text the last goes to a line of its own, its word whole.
                    Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(Theme.Space.l),
                ) {
                    for ((id, name) in newTerminalModes) {
                        val on = mode == id
                        Text(
                            "${if (on) "<x>" else "< >"} $name", Modifier.clickable(role = Role.RadioButton) { pick(id) }.padding(vertical = 4.dp),
                            color = if (on) Theme.ink else Theme.secondaryInk, style = mono(14), maxLines = 1,
                        )
                    }
                }
                if (mode == "bypass") {
                    Text("agent 的任何操作都不再询问你；禁区和凭据网关仍然生效。", color = Theme.waiting, style = plain(13))
                }
            }
        }
        HairRule()
        Column(
            Modifier.fillMaxWidth().background(Theme.base).padding(horizontal = Theme.Space.l, vertical = Theme.Space.m),
            verticalArrangement = Arrangement.spacedBy(Theme.Space.s),
        ) {
            error?.let { Text(it, color = Theme.failed, style = plain(13)) }
            val canStart = !starting && agent in installed && folder.trim().isNotEmpty() && model.api != null && !NewSessionTrust.blocks(trustBox, trust.ticked)
            if (starting) StartingButton() else SquareButton(if (forRoom != null) "Add" else "Start", onClick = ::start, prominent = true, enabled = canStart)
        }
    }
}

/** `Trust This Folder` under the folder: greyed where there is nothing to choose, why beside it ([NewSessionTrust]). */
@Composable
private fun TrustLine(box: NewSessionTrust.Box, ticked: Boolean, set: (Boolean) -> Unit) {
    val classic = LocalLook.current.isClassic
    val on = NewSessionTrust.shownTicked(box, ticked)
    val mine = NewSessionTrust.mayToggle(box, ticked)
    Column(
        Modifier.fillMaxWidth().toggleable(value = on, enabled = mine, role = Role.Checkbox) { set(!ticked) }.padding(vertical = 6.dp),
        verticalArrangement = Arrangement.spacedBy(3.dp),
    ) {
        Row(Modifier.alpha(if (mine) 1f else 0.5f), horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
            com.agentswitch.android.settings.ChoiceMark(on, box = true)
            Text(NewSessionTrust.title, color = Theme.ink, style = if (classic) plain(15) else mono(13))
        }
        NewSessionTrust.note(box)?.let { Text(it, color = Theme.secondaryInk, style = plain(13)) }
    }
}

/** `[ Starting ⠋ ]`: the start button while the Mac makes the terminal (the button's own word cannot hold a spinner). */
@Composable
private fun StartingButton() {
    val classic = LocalLook.current.isClassic
    if (classic) {
        Row(
            Modifier.fillMaxWidth().background(Theme.fill, RoundedCornerShape(10.dp)).padding(vertical = 10.dp),
            horizontalArrangement = Arrangement.spacedBy(6.dp, Alignment.CenterHorizontally), verticalAlignment = Alignment.CenterVertically,
        ) {
            Text("Starting", color = Theme.onFill, style = plain(15, FontWeight.SemiBold))
            BrailleSpinner(color = Theme.onFill)
        }
    } else {
        Row(
            Modifier.fillMaxWidth().background(Theme.fill).border(1.dp, Theme.fill).padding(vertical = 10.dp),
            horizontalArrangement = Arrangement.spacedBy(6.dp, Alignment.CenterHorizontally), verticalAlignment = Alignment.CenterVertically,
        ) {
            Text("[ Starting", color = Theme.base, style = mono(14, FontWeight.Medium))
            BrailleSpinner(color = Theme.base)
            Text("]", color = Theme.base, style = mono(14, FontWeight.Medium))
        }
    }
}

/** A field that opens a menu: framed (a round field on its own ground in the classic look), its glyph at the right. */
@Composable
private fun Dropdown(enabled: Boolean = true, onOpen: (Rect) -> Unit, content: @Composable androidx.compose.foundation.layout.RowScope.() -> Unit) {
    val classic = LocalLook.current.isClassic
    var bounds by remember { mutableStateOf(Rect.Zero) }
    Row(
        Modifier.fillMaxWidth().onGloballyPositioned { bounds = it.boundsInRoot() }
            .then(if (enabled) Modifier else Modifier.alpha(0.45f))
            .grounded(if (classic) Theme.panel else Color.Transparent, 10.dp)
            .framed(if (classic) Color.Transparent else Theme.line, 10.dp)
            .clickable(enabled, role = Role.DropdownList) { onOpen(bounds) }
            .padding(horizontal = 12.dp, vertical = 10.dp),
        horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically,
    ) {
        content()
        LookGlyph("▾", LookSymbol.ChevronDown, color = Theme.secondaryInk)
    }
}

/**
 * An agent's tile: a 2 dp ink frame once picked; while a finger is on it, raised at once. Not on this Mac: half of it
 * dithered away (the desktop's), not faded.
 */
@Composable
private fun AgentTile(id: String, name: String, on: Boolean, installed: Boolean, modifier: Modifier, onPick: () -> Unit) {
    val classic = LocalLook.current.isClassic
    val source = remember { MutableInteractionSource() }
    val pressed = source.collectIsPressedAsState().value
    val shape = if (classic) RoundedCornerShape(12.dp) else androidx.compose.ui.graphics.RectangleShape
    val frame = if (classic) Modifier.background(if (pressed) Theme.raised else Theme.panel, shape).then(if (on) Modifier.border(2.dp, Theme.signal, shape) else Modifier)
    else Modifier.background(if (pressed) Theme.raised else Color.Transparent).border(if (on) 2.dp else 1.dp, if (on || pressed) Theme.ink else Theme.line)
    Box(
        modifier.dithered(!installed).then(frame)
            .clickable(source, null, enabled = installed, role = Role.RadioButton, onClick = onPick)
            .semantics { contentDescription = name; selected = on },
    ) {
        Column(Modifier.fillMaxWidth().padding(12.dp).glitch(on), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            // The agent's logo as its own program draws it (the Mac's tiles, user #590): whole for the one chosen,
            // a little fainter for the others, faint where it is not installed; the tile's frame says which is chosen.
            com.agentswitch.android.design.AgentLogo(id, Modifier.alpha(if (on) 1f else if (installed) 0.85f else 0.4f), size = 24.dp, bare = true)
            Text(name, color = if (installed) Theme.ink else Theme.inkDim, style = mono(13), maxLines = 1)
            if (!installed) Text("Not Installed", color = Theme.inkDim, style = mono(11))
        }
    }
}

/**
 * The folder line: a prompt (`❯`, a folder in the classic look) with a block caret after the text while it is not being
 * typed in (the system's caret then takes over), a rule under it; a round field in the classic look. A folder is a
 * path: `style` is code in New, mono where the Swift says so.
 */
@OptIn(androidx.compose.foundation.ExperimentalFoundationApi::class)
@Composable
fun FolderPrompt(value: String, onChange: (String) -> Unit, style: TextStyle, classic: Boolean = LocalLook.current.isClassic) {
    var focused by remember { mutableStateOf(false) }
    // zsh-like completion of the folder being typed (path-completion/brief.md): the Mac's own folders, read while the
    // line is open, offered under it.
    val api = LocalAppModel.current.api
    val completion = remember(api) { FolderCompletion(api) }
    // The text with its caret: a folder taken (or one chosen below) puts the caret at its end.
    var field by remember { mutableStateOf(TextFieldValue(value, TextRange(value.length))) }
    val shown = if (field.text == value) field else TextFieldValue(value, TextRange(value.length))
    fun write(text: String) { field = TextFieldValue(text, TextRange(text.length)); onChange(text) }
    FolderCompletionLoader(completion, value, focused)
    // The strip opens under the line, where the keyboard may be: the page scrolls it into sight.
    val sight = remember { BringIntoViewRequester() }
    val strip = focused && completion.shown
    // Again as the keyboard rises (it takes the room the strip had).
    val keyboard = WindowInsets.ime.getBottom(LocalDensity.current)
    LaunchedEffect(strip, completion.list, keyboard) { if (strip) { delay(80); sight.bringIntoView() } }
    Column(Modifier.bringIntoViewRequester(sight)) {
        Row(
            Modifier.fillMaxWidth().then(if (classic) Modifier.grounded(Theme.panel, 10.dp).padding(horizontal = 12.dp, vertical = 10.dp) else Modifier.padding(vertical = 8.dp)),
            horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically,
        ) {
            if (classic) LookSymbolIcon(LookSymbol.Folder, side = 14.dp, color = Theme.inkDim)
            else Text("❯", color = Theme.signal, style = mono(14))
            Box(Modifier.weight(1f).clipToBounds()) {
                BasicTextField(
                    shown,
                    { next ->
                        field = next
                        if (next.text != value) { completion.typed(next.text); onChange(next.text) }
                    },
                    Modifier.fillMaxWidth().onFocusChanged { focused = it.isFocused }.onPreviewKeyEvent { e ->
                        when (val r = completion.key(e, shown.text, atEnd = shown.selection.collapsed && shown.selection.end == shown.text.length)) {
                            FolderCompletion.Result.Pass -> false
                            FolderCompletion.Result.Used -> true
                            is FolderCompletion.Result.Write -> { write(r.text); true }
                        }
                    },
                    singleLine = true, textStyle = style.copy(color = Theme.ink), cursorBrush = SolidColor(Theme.signal),
                    keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.None, autoCorrectEnabled = false),
                    decorationBox = { inner ->
                        Box {
                            if (shown.text.isEmpty()) Text("~/project", color = Theme.inkDim, style = style, maxLines = 1)
                            inner()
                        }
                    },
                )
                // The prompt's block caret after the text while it is not being typed in.
                if (!focused && !classic) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Text(value, color = Color.Transparent, style = style, maxLines = 1, softWrap = false, overflow = TextOverflow.Clip)
                        Box(Modifier.padding(start = 1.dp)) { BlockCaret(width = 8.dp, height = 17.dp) }
                    }
                }
            }
        }
        if (!classic) HairRule()
        if (strip) FolderCompletionStrip(completion, mono(13)) { name -> write(completion.take(name)) }
    }
}
