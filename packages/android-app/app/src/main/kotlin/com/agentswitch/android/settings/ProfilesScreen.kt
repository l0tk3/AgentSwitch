package com.agentswitch.android.settings

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.toggleable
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
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.unit.dp
import com.agentswitch.android.LocalAppModel
import com.agentswitch.android.LocalNav
import com.agentswitch.android.Nav
import com.agentswitch.android.components.ErrorText
import com.agentswitch.android.demo.LocalDemo
import com.agentswitch.android.design.BrailleSpinner
import com.agentswitch.android.design.FormRow
import com.agentswitch.android.design.FormSection
import com.agentswitch.android.design.PixelBox
import com.agentswitch.android.design.PixelBoxEffect
import com.agentswitch.android.design.Theme
import com.agentswitch.android.design.code
import com.agentswitch.android.design.lookShape
import com.agentswitch.android.design.mono
import com.agentswitch.android.design.plain
import com.agentswitch.android.terminals.ProfileDot
import com.agentswitch.kit.api.APIError
import com.agentswitch.kit.api.AddonResult
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.ModelProbe
import com.agentswitch.kit.api.ProfileAddon
import com.agentswitch.kit.api.ProfileAddons
import com.agentswitch.kit.api.ProfileChoice
import com.agentswitch.kit.api.ProfileChoices
import com.agentswitch.kit.api.ProfileColor
import com.agentswitch.kit.api.ProfileHealth
import com.agentswitch.kit.api.checkProfileHealth
import com.agentswitch.kit.api.clearDefaultProfileApi
import com.agentswitch.kit.api.codexCopyOptions
import com.agentswitch.kit.api.createProfile
import com.agentswitch.kit.api.deleteProfile
import com.agentswitch.kit.api.isolateCodexProfile
import com.agentswitch.kit.api.probeProfileModels
import com.agentswitch.kit.api.profileAddons
import com.agentswitch.kit.api.profileHealth
import com.agentswitch.kit.api.profiles
import com.agentswitch.kit.api.removeAddonFile
import com.agentswitch.kit.api.removeAddonServer
import com.agentswitch.kit.api.renameProfile
import com.agentswitch.kit.api.setCurrentProfile
import com.agentswitch.kit.api.setProfileApi
import com.agentswitch.kit.api.setProfileColor
import com.agentswitch.kit.api.switchAddonServer
import com.agentswitch.kit.api.vaultSeal
import com.agentswitch.kit.feed.ModelName
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

// 设置 › Profiles (docs/profiles-v0.md; user #888: 在移动设备上管理配置), page for page the iPhone's ProfilesScreen.swift:
// each agent's profiles with how each was last found; a profile's page — the one new terminals start under, its name
// and colour, its key, its proxy, what it has installed, a Codex profile given a folder of its own, deleting it. A key
// is sealed by the Mac (`vaultSeal`) before it is sent, never shown. Installing an MCP server stays on the Mac.

/** The agents in the order the Mac lists them. */
private val AGENTS = listOf("claude-code", "codex", "opencode", "pi", "grok", "agy")

fun Nav.openProfiles() = push("profiles") { OfOneMac { ProfilesView() } }
fun Nav.openProfile(agent: String, id: String) = push("profiles/$agent/$id") { OfOneMac { ProfileDetailView(agent, id) } }
fun Nav.openNewProfile(agent: String, kinds: List<String>) = push("profiles/$agent/new") { OfOneMac { NewProfileView(agent, kinds) } }
fun Nav.openIsolate(id: String, name: String) = push("profiles/codex/$id/isolate") { OfOneMac { CodexIsolateView(id, name) } }
fun Nav.openAddons(agent: String, id: String) = push("profiles/$agent/$id/addons") { OfOneMac { ProfileAddonsView(agent, id) } }

/** The demo's profiles: a Codex key profile through a relay and one made before profiles had folders of their own. */
private val demoProfiles: Map<String, ProfileChoices> = mapOf(
    "claude-code" to ProfileChoices("abc123def0", listOf(
        ProfileChoice("default", "Default", account = "me@example.com"),
        ProfileChoice("abc123def0", "cwork1", account = "work@example.com", color = ProfileColor.Violet),
        ProfileChoice("abc123def1", "side", color = ProfileColor.Mint),
    ), creatable = true, kinds = listOf("subscription", "api")),
    "codex" to ProfileChoices("default", listOf(
        ProfileChoice("default", "Default", account = "me@example.com"),
        ProfileChoice("c0dex00001", "relay", color = ProfileColor.Sand, paysByKey = true, isolated = true, baseUrl = "https://relay.example/v1", model = "gpt-daybreak-blue-latest"),
        ProfileChoice("c0dex00002", "team", account = "team@example.com", color = ProfileColor.Orchid),
    ), creatable = true, kinds = listOf("subscription", "api"), defaultKey = true),
    "agy" to ProfileChoices("default", listOf(
        ProfileChoice("default", "Default", account = "me@example.com"),
        ProfileChoice("a9y0000001", "gemini-key", color = ProfileColor.Mint, paysByKey = true, model = "gemini-2.5-pro"),
    ), creatable = true, kinds = listOf("api"), defaultKey = true),
)

/** One call to the Mac, said to be under way meanwhile, what went wrong said through `setError`. */
@Composable
private fun rememberRun(busy: Boolean, setBusy: (Boolean) -> Unit, setError: (String?) -> Unit): (suspend (AgentSwitchAPI) -> Unit) -> Unit {
    val model = LocalAppModel.current
    return { work ->
        val api = model.api
        if (!busy && api != null) {
            setBusy(true)
            model.scope.launch {
                try {
                    work(api)
                    setError(null)
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    if (e is APIError.Http && e.status == 404) setError("这台 Mac 上的 AgentSwitch 还不能从手机管理配置：在 Mac 上更新 AgentSwitch")
                    else { model.handle(e, api); setError(e.message ?: e.javaClass.simpleName) }
                } finally {
                    setBusy(false)
                }
            }
        }
    }
}

/** The list: a section an agent, a row a profile. */
@Composable
fun ProfilesView() {
    val model = LocalAppModel.current
    val nav = LocalNav.current
    val demo = LocalDemo.current
    var profiles by remember { mutableStateOf<Map<String, ProfileChoices>>(emptyMap()) }
    var health by remember { mutableStateOf<Map<String, ProfileHealth>>(emptyMap()) }
    var error by remember { mutableStateOf<String?>(null) }

    suspend fun load() {
        val api = model.api
        if (api == null) { if (demo) profiles = demoProfiles; return }
        try {
            profiles = api.profiles()
            health = runCatching { api.profileHealth() }.getOrDefault(health)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            model.handle(e, api)
            error = e.message ?: e.javaClass.simpleName
        }
    }
    LaunchedEffect(model.api) { load() }

    ProxyPage("Profiles", back = "Settings") {
        error?.let { FormSection { FormRow(first = true) { ErrorText(it, { error = null }) } } }
        for (agent in AGENTS) {
            val list = profiles[agent] ?: continue
            FormSection(ModelName.harness(agent)) {
                for ((i, profile) in list.profiles.withIndex()) {
                    NavRow({ nav.openProfile(agent, profile.id) }, first = i == 0) {
                        ProfileRowContent(profile, current = list.current == profile.id && list.several, health = health["$agent.${profile.id}"], modifier = Modifier.weight(1f))
                    }
                }
                if (list.creatable) FormButton("New Profile…", { nav.openNewProfile(agent, list.kinds) })
            }
        }
    }
}

@Composable
private fun ProfileRowContent(profile: ProfileChoice, current: Boolean, health: ProfileHealth?, modifier: Modifier) {
    Row(modifier, horizontalArrangement = Arrangement.spacedBy(Theme.Space.s), verticalAlignment = Alignment.CenterVertically) {
        profile.color?.let { ProfileDot(it) }
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Text(profile.name, color = Theme.ink, style = plain(16), maxLines = 1)
            Text(listOfNotNull(profile.who, if (profile.isolated) "Isolated" else null, if (current) "New Terminals" else null).joinToString(" · "),
                color = Theme.secondaryInk, style = mono(12), maxLines = 1)
        }
        if (health != null && health.status != "unknown") HealthWord(health)
    }
}

@Composable
private fun HealthWord(health: ProfileHealth) {
    Text(health.word, color = when (health.status) { "healthy" -> Theme.secondaryInk; "warning" -> Theme.waiting; else -> Theme.failed }, style = mono(12))
}

// MARK: - A profile

/** One profile's page: what is done to it, each a row; the dangerous ones asked once more. */
@Composable
fun ProfileDetailView(agent: String, id: String) {
    val model = LocalAppModel.current
    val nav = LocalNav.current
    val demo = LocalDemo.current
    var all by remember { mutableStateOf<Map<String, ProfileChoices>>(emptyMap()) }
    var health by remember { mutableStateOf<ProfileHealth?>(null) }
    var name by remember { mutableStateOf("") }
    var baseUrl by remember { mutableStateOf("") }
    var modelName by remember { mutableStateOf("") }
    var key by remember { mutableStateOf("") }
    var useKey by remember { mutableStateOf(false) }
    var probe by remember { mutableStateOf<ModelProbe?>(null) }
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    var confirmDelete by remember { mutableStateOf(false) }
    var confirmClearKey by remember { mutableStateOf(false) }
    val run = rememberRun(busy, { busy = it }, { error = it })

    val list = all[agent]
    val profile = list?.profiles?.firstOrNull { it.id == id }

    fun show(agents: Map<String, ProfileChoices>) {
        all = agents
        val p = agents[agent]?.profiles?.firstOrNull { it.id == id } ?: return
        name = p.name
        baseUrl = p.baseUrl ?: ""
        modelName = p.model ?: ""
        useKey = p.paysByKey
    }

    suspend fun load() {
        val api = model.api
        if (api == null) { if (demo) show(demoProfiles); return }
        try {
            show(api.profiles())
            health = runCatching { api.profileHealth()["$agent.$id"] }.getOrNull() ?: health
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            model.handle(e, api)
            error = e.message ?: e.javaClass.simpleName
        }
    }
    LaunchedEffect(model.api) { load() }

    PixelBoxEffect(confirmDelete, { confirmDelete = false }) {
        PixelBox(head = "删除「${profile?.name ?: ""}」？", tone = PixelBox.Tone.Red,
            actions = listOf(PixelBox.Action("Delete", PixelBox.Action.Role.Destructive) {
                val asked = model.api
                val leave = nav.leaveLater { model.isCurrent(asked) }
                run { api -> show(api.deleteProfile(agent, id)); leave() }
            }))
    }
    PixelBoxEffect(confirmClearKey, { confirmClearKey = false }) {
        PixelBox(
            head = "切回账号登录？", tone = PixelBox.Tone.Amber,
            message = "切回账号登录后，Default 上已保存的 API Key 与自定义地址将被删除。",
            actions = listOf(PixelBox.Action("Switch to Account", PixelBox.Action.Role.Destructive) {
                run { api -> show(api.clearDefaultProfileApi(agent)); key = ""; probe = null }
            }),
        )
    }

    ProxyPage(profile?.name ?: "Profile", back = "Profiles", trailing = { if (busy) BrailleSpinner() }) {
        error?.let { FormSection { FormRow(first = true) { ErrorText(it, { error = null }) } } }
        if (profile == null) return@ProxyPage
        FormSection {
            ValueRow("Account", profile.who, first = true)
            FormRow {
                Text("Health", color = Theme.ink, style = plain(16))
                Spacer(Modifier.weight(1f))
                val h = health
                if (h != null) HealthWord(h) else Text("Unknown", color = Theme.secondaryInk, style = mono(12))
            }
            health?.let { h -> if (h.message.isNotEmpty() && h.status != "healthy") FormNote(h.message, color = Theme.waiting) }
            FormButton("Check Now", { run { api -> health = api.checkProfileHealth(agent, id) } }, enabled = !busy)
            if (list.several && list.current != id) FormButton("Use for New Terminals", { run { api -> show(api.setCurrentProfile(agent, id)) } }, enabled = !busy)
        }
        if (!profile.isDefault) {
            FormSection("Profile") {
                FormRow(first = true) {
                    Text("Name", color = Theme.ink, style = plain(16))
                    Spacer(Modifier.width(8.dp))
                    RightField(name, { name = it }, "Name", Modifier.weight(1f))
                }
                val typed = name.trim()
                if (typed.isNotEmpty() && typed != profile.name) FormButton("Rename", { run { api -> show(api.renameProfile(agent, id, typed)) } }, enabled = !busy)
                FormRow {
                    Text("Color", color = Theme.ink, style = plain(16))
                    Spacer(Modifier.weight(1f))
                    for (color in ProfileColor.entries) {
                        Row(Modifier.padding(start = 8.dp).clickableNoRipple { if (color != profile.color) run { api -> show(api.setProfileColor(agent, id, color)) } }) {
                            ProfileDot(color, side = if (color == profile.color) 14.dp else 9.dp)
                        }
                    }
                }
            }
        }
        if (profile.isDefault && list.defaultKey) {
            FormSection("Sign-In") {
                FormRow(first = true) {
                    Segmented(listOf("Account", "API Key"), if (useKey) 1 else 0, { idx ->
                        if (idx == 1) useKey = true
                        else if (profile.paysByKey) confirmClearKey = true
                        else { useKey = false; key = ""; probe = null }
                    })
                }
            }
        }
        val showApi = profile.paysByKey || (profile.isDefault && list.defaultKey && useKey)
        if (showApi) {
            val canSave = !busy && (profile.paysByKey || key.isNotBlank())
            val canProbe = !busy && (profile.paysByKey || key.isNotBlank())
            FormSection("API Key", footer = apiKeyFooter(agent)) {
                FormRow(first = true) {
                    Text("Base URL", color = Theme.ink, style = plain(16))
                    Spacer(Modifier.width(8.dp))
                    RightField(baseUrl, { baseUrl = it }, apiBasePlaceholder(agent), Modifier.weight(1f), style = code(13),
                        keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.None, autoCorrectEnabled = false, keyboardType = KeyboardType.Uri))
                }
                FormRow {
                    Text("Model", color = Theme.ink, style = plain(16))
                    Spacer(Modifier.width(8.dp))
                    RightField(modelName, { modelName = it }, apiModelPlaceholder(agent), Modifier.weight(1f), style = code(13),
                        keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.None, autoCorrectEnabled = false))
                }
                FormRow {
                    Text("API Key", color = Theme.ink, style = plain(16))
                    Spacer(Modifier.width(8.dp))
                    RightField(key, { key = it }, if (profile.paysByKey) "Kept" else "Required", Modifier.weight(1f), keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password),
                        visualTransformation = PasswordVisualTransformation())
                }
                FormButton("List Models", {
                    val typedKey = key.trim(); val base = baseUrl.trim()
                    run { api ->
                        val sealed = if (typedKey.isEmpty()) null else api.vaultSeal(typedKey)
                        val stored = if (profile.paysByKey && typedKey.isEmpty()) id else null
                        probe = api.probeProfileModels(agent, sealed, base.ifEmpty { null }, stored)
                    }
                }, enabled = canProbe)
                probe?.let { ModelProbeRows(it, selected = modelName, onPick = { modelName = it }) }
                FormButton("Save", {
                    val typedKey = key.trim(); val base = baseUrl.trim(); val chosen = modelName.trim()
                    run { api ->
                        // A new key is sealed by the Mac under its own vault key: the ciphertext is what is sent and kept.
                        val sealed = if (typedKey.isEmpty()) null else api.vaultSeal(typedKey)
                        key = ""
                        show(api.setProfileApi(agent, id, sealed, base.ifEmpty { null }, chosen.ifEmpty { null }))
                    }
                }, enabled = canSave)
            }
        }
        FormSection {
            var first = true
            if (profile.canHaveProxy(agent)) {
                NavRow({ nav.openProxy(ProxyTarget.Profile(agent, profile)) }, first = true) {
                    Text("Proxy", color = Theme.ink, style = plain(16))
                    Spacer(Modifier.weight(1f))
                    Text(profile.way, color = Theme.secondaryInk, style = mono(13), maxLines = 1)
                }
                first = false
            }
            NavRow({ nav.openAddons(agent, id) }, first = first) {
                Text("Add-Ons", Modifier.weight(1f), color = Theme.ink, style = plain(16))
            }
        }
        if (!profile.isDefault) {
            FormSection {
                if (agent == "codex" && !profile.isolated) FormButton("Make Independent…", { nav.openIsolate(id, profile.name) }, first = true, enabled = !busy)
                FormButton("Delete…", { confirmDelete = true }, first = !(agent == "codex" && !profile.isolated), enabled = !busy, destructive = true)
            }
        }
    }
}

/** A tap with no ripple (a colour swatch). */
private fun Modifier.clickableNoRipple(onClick: () -> Unit): Modifier = clickable(interactionSource = null, indication = null, onClick = onClick)

private fun apiBasePlaceholder(agent: String): String = if (agent == "agy") "Google’s Own" else "Vendor’s Own"

private fun apiModelPlaceholder(agent: String): String = if (agent == "agy") "Antigravity Model ID" else "Default"

private fun apiKeyFooter(agent: String): String? =
    if (agent == "agy") "Base URL 留空即 Google 官方 Gemini 接口；Model 填 Antigravity 在 Key 模式下认的模型 ID，可点 List Models 探测。" else null

/** Probed models from `POST /profiles/models`, as selectable chips plus any status note. */
@Composable
private fun ModelProbeRows(probe: ModelProbe, selected: String, onPick: (String) -> Unit) {
    probe.note?.let { FormNote(it, color = if (probe.isProblem) Theme.failed else Theme.secondaryInk) }
    if (probe.models.isNotEmpty()) {
        FormRow {
            Row(
                Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()),
                horizontalArrangement = Arrangement.spacedBy(6.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                for (id in probe.models) {
                    val on = selected.trim() == id
                    val shape = lookShape(8.dp)
                    Text(
                        id,
                        Modifier
                            .background(if (on) Theme.signal.copy(alpha = 0.16f) else Theme.raised, shape)
                            .border(1.dp, if (on) Theme.signal else Theme.line, shape)
                            .clickable(role = Role.Button) { onPick(id) }
                            .padding(horizontal = 9.dp, vertical = 6.dp),
                        color = if (on) Theme.signal else Theme.ink,
                        style = code(12),
                        maxLines = 1,
                    )
                }
            }
        }
    }
}

// MARK: - A new profile

/** A new profile: its name and how it signs in. One that pays by a key is given the key here (sealed by the Mac). */
@Composable
fun NewProfileView(agent: String, kinds: List<String>) {
    val model = LocalAppModel.current
    val nav = LocalNav.current
    var name by remember { mutableStateOf("") }
    var kind by remember { mutableStateOf(if (kinds.size == 1) kinds[0] else "subscription") }
    var key by remember { mutableStateOf("") }
    var baseUrl by remember { mutableStateOf("") }
    var modelName by remember { mutableStateOf("") }
    var probe by remember { mutableStateOf<ModelProbe?>(null) }
    var copyOptions by remember { mutableStateOf<List<String>>(emptyList()) }
    var copies by remember { mutableStateOf<Set<String>>(emptySet()) }
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    val run = rememberRun(busy, { busy = it }, { error = it })
    LaunchedEffect(model.api) { if (agent == "codex") model.api?.let { api -> copyOptions = runCatching { api.codexCopyOptions() }.getOrDefault(emptyList()) } }

    val byKey = kind == "api"
    val ready = name.isNotBlank() && (!byKey || key.isNotBlank())
    ProxyPage("New Profile · ${ModelName.harness(agent)}", back = "Profiles", trailing = {
        if (busy) BrailleSpinner() else Text("Create", Modifier.padding(end = 8.dp).then(if (ready) Modifier.clickableNoRipple {
            val typed = name.trim(); val k = key.trim(); val base = baseUrl.trim(); val m = modelName.trim()
            val chosen = if (agent == "codex") copyOptions.filter { it in copies } else null
            val asked = model.api
            val leave = nav.leaveLater { model.isCurrent(asked) }
            run { api ->
                val sealed = if (byKey) api.vaultSeal(k) else null
                api.createProfile(agent, typed, sealed, base.ifEmpty { null }, m.ifEmpty { null }, chosen)
                leave()
            }
        } else Modifier), color = if (ready) Theme.signal else Theme.inkDim, style = plain(16))
    }) {
        error?.let { FormSection { FormRow(first = true) { ErrorText(it, { error = null }) } } }
        FormSection {
            FormRow(first = true) {
                Text("Name", color = Theme.ink, style = plain(16))
                Spacer(Modifier.width(8.dp))
                RightField(name, { name = it }, "Name", Modifier.weight(1f))
            }
            if (kinds.size > 1) FormRow { Segmented(listOf("Account", "API Key"), if (byKey) 1 else 0, { kind = if (it == 1) "api" else "subscription" }) }
        }
        if (byKey) {
            FormSection("API Key", footer = apiKeyFooter(agent)) {
                FormRow(first = true) {
                    Text("API Key", color = Theme.ink, style = plain(16))
                    Spacer(Modifier.width(8.dp))
                    RightField(key, { key = it }, "Required", Modifier.weight(1f), keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password), visualTransformation = PasswordVisualTransformation())
                }
                FormRow {
                    Text("Base URL", color = Theme.ink, style = plain(16))
                    Spacer(Modifier.width(8.dp))
                    RightField(baseUrl, { baseUrl = it }, apiBasePlaceholder(agent), Modifier.weight(1f), style = code(13),
                        keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.None, autoCorrectEnabled = false, keyboardType = KeyboardType.Uri))
                }
                FormRow {
                    Text("Model", color = Theme.ink, style = plain(16))
                    Spacer(Modifier.width(8.dp))
                    RightField(modelName, { modelName = it }, apiModelPlaceholder(agent), Modifier.weight(1f), style = code(13),
                        keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.None, autoCorrectEnabled = false))
                }
                FormButton("List Models", {
                    val typedKey = key.trim(); val base = baseUrl.trim()
                    run { api ->
                        val sealed = api.vaultSeal(typedKey)
                        probe = api.probeProfileModels(agent, sealed, base.ifEmpty { null })
                    }
                }, enabled = !busy && key.isNotBlank())
                probe?.let { ModelProbeRows(it, selected = modelName, onPick = { modelName = it }) }
            }
        }
        if (agent == "codex" && copyOptions.isNotEmpty()) {
            FormSection("Copy from Default") {
                for ((i, item) in copyOptions.withIndex()) SwitchRow(item, item in copies, { on -> copies = if (on) copies + item else copies - item }, first = i == 0)
            }
        }
    }
}

// MARK: - Make Independent

/** A Codex profile given a folder of its own: what of the Mac's own Codex it takes a copy of — all of it unless unticked. */
@Composable
fun CodexIsolateView(id: String, name: String) {
    val model = LocalAppModel.current
    val nav = LocalNav.current
    var options by remember { mutableStateOf<List<String>?>(null) }
    var carry by remember { mutableStateOf<Set<String>>(emptySet()) }
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    var inUse by remember { mutableStateOf(false) }
    val run = rememberRun(busy, { busy = it }, { error = it; if (it?.contains("终端") == true) inUse = true })
    LaunchedEffect(model.api) {
        val got = model.api?.let { api -> runCatching { api.codexCopyOptions() }.getOrDefault(emptyList()) } ?: listOf("config.toml", "AGENTS.md", "skills", "rules", "prompts", "plugins")
        options = got
        carry = got.toSet()
    }
    fun go(endTerminals: Boolean) {
        val chosen = (options ?: emptyList()).filter { it in carry }
        val asked = model.api
        val leave = nav.leaveLater { model.isCurrent(asked) }
        run { api -> api.isolateCodexProfile(id, chosen, endTerminals); leave() }
    }
    ProxyPage("Make Independent · $name", back = "Profile", trailing = {
        if (busy) BrailleSpinner() else Text("Make Independent", Modifier.padding(end = 8.dp).then(if (options != null) Modifier.clickableNoRipple { go(false) } else Modifier),
            color = if (options != null) Theme.signal else Theme.inkDim, style = plain(16))
    }) {
        error?.let { FormSection { FormRow(first = true) { ErrorText(it, { error = null }) } } }
        FormSection("Copy from Default") {
            val list = options
            if (list == null) FormRow(first = true) { BrailleSpinner() }
            else for ((i, item) in list.withIndex()) SwitchRow(item, item in carry, { on -> carry = if (on) carry + item else carry - item }, first = i == 0)
        }
        if (inUse) FormSection { FormButton("End Terminals and Make Independent", { go(true) }, first = true, enabled = !busy) }
    }
}

// MARK: - Add-Ons

/** What a profile has installed, a section a kind: an MCP server switched, a server or a skill removed (asked once). */
@Composable
fun ProfileAddonsView(agent: String, id: String) {
    val model = LocalAppModel.current
    var data by remember { mutableStateOf<ProfileAddons?>(null) }
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    var removing by remember { mutableStateOf<ProfileAddon?>(null) }

    /** [api]'s, and nothing when another Mac was chosen since. */
    suspend fun load(api: AgentSwitchAPI?) {
        if (api == null || !model.isCurrent(api)) return
        try {
            data = api.profileAddons(agent)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            if (e is APIError.Http && e.status == 404) error = "这台 Mac 上的 AgentSwitch 还不能从手机看 Add-Ons：在 Mac 上更新 AgentSwitch"
            else { model.handle(e, api); error = e.message ?: e.javaClass.simpleName }
        }
    }
    LaunchedEffect(model.api) { load(model.api) }

    fun change(work: suspend (AgentSwitchAPI) -> List<AddonResult>) {
        val api = model.api
        if (busy || api == null) return
        busy = true
        model.scope.launch {
            try {
                val results = work(api)
                error = results.firstOrNull { !it.ok }?.let { it.said.ifEmpty { "没有改成" } }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                model.handle(e, api); error = e.message ?: e.javaClass.simpleName
            } finally {
                load(api)
                busy = false
            }
        }
    }

    PixelBoxEffect(removing, { removing = null }) { item ->
        PixelBox(head = "移除「${item.name}」？", tone = PixelBox.Tone.Red, actions = listOf(PixelBox.Action("Remove", PixelBox.Action.Role.Destructive) {
            removing = null
            change { api -> if (item.kind == "mcp") api.removeAddonServer(agent, item.name, listOf(id)) else api.removeAddonFile(agent, item.kind, item.name, listOf(id)) }
        }))
    }

    ProxyPage("Add-Ons", back = "Profile", trailing = { if (busy) BrailleSpinner() }) {
        error?.let { FormSection { FormRow(first = true) { ErrorText(it, { error = null }) } } }
        val d = data
        if (d == null) { FormSection { FormRow(first = true) { BrailleSpinner() } }; return@ProxyPage }
        for (kind in d.kinds) {
            val rows = d.items(id).filter { it.kind == kind }
            FormSection(ProfileAddons.title(kind)) {
                if (rows.isEmpty()) FormRow(first = true) { Text("None", color = Theme.secondaryInk, style = plain(15)) }
                for ((i, item) in rows.withIndex()) {
                    val changeable = !item.shared && item.kind != "plugins"
                    val mcpToggle = item.kind == "mcp" && !item.shared
                    val content: @Composable () -> Unit = {
                        FormRow(
                            modifier = if (mcpToggle) Modifier.toggleable(value = item.isOn, enabled = !busy, role = Role.Switch) { on ->
                                change { api -> api.switchAddonServer(agent, item.name, on, listOf(id)) }
                            } else Modifier,
                            first = i == 0,
                        ) {
                            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                                Text(item.name, color = Theme.ink, style = code(14), maxLines = 1,
                                    textDecoration = if (item.isOn) null else TextDecoration.LineThrough)
                                (item.about ?: item.command)?.takeIf { it.isNotEmpty() }?.let { Text(it, color = Theme.secondaryInk, style = plain(13), maxLines = 2) }
                            }
                            if (item.shared) Text("Shared", color = Theme.waiting, style = mono(12))
                            if (mcpToggle) com.agentswitch.android.design.LookSwitch(item.isOn, null, enabled = !busy, decorative = true)
                        }
                    }
                    if (changeable) SwipeRow({ removing = item }) { content() } else content()
                }
            }
        }
    }
}
