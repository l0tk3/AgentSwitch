package com.agentswitch.android.settings

import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import com.agentswitch.android.LocalAppModel
import com.agentswitch.android.Nav
import com.agentswitch.android.components.ErrorText
import com.agentswitch.android.demo.DemoData
import com.agentswitch.android.demo.LocalDemo
import com.agentswitch.android.design.BrailleSpinner
import com.agentswitch.android.design.FormRow
import com.agentswitch.android.design.FormSection
import com.agentswitch.android.design.Theme
import com.agentswitch.android.design.code
import com.agentswitch.android.design.mono
import com.agentswitch.android.design.plain
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.APIError
import com.agentswitch.kit.api.BrowserProxyState
import com.agentswitch.kit.api.ProfileChoice
import com.agentswitch.kit.api.ProxyDraft
import com.agentswitch.kit.api.ProxyRequest
import com.agentswitch.kit.api.ProxySetting
import com.agentswitch.kit.api.ProxyText
import com.agentswitch.kit.api.browserProxy
import com.agentswitch.kit.api.checkProfileExit
import com.agentswitch.kit.api.profiles
import com.agentswitch.kit.api.restartBrowser
import com.agentswitch.kit.api.setBrowserProxy
import com.agentswitch.kit.api.setProfileProxy
import com.agentswitch.kit.api.vaultSeal
import com.agentswitch.kit.feed.ModelName
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

/** Whose proxy a form sets, as a place to go to from Settings. */
sealed class ProxyTarget {
    /** The browser everything shares. */
    data object Browser : ProxyTarget()

    /** One of an agent's profiles that supports an independent proxy (non-Default, or Default on Claude Code / Codex / Antigravity). */
    data class Profile(val agent: String, val profile: ProfileChoice) : ProxyTarget()

    val title: String
        get() = when (this) {
            Browser -> "Shared Browser"
            is Profile -> if (profile.isDefault) "${ModelName.harness(agent)} · ${profile.name}" else profile.name
        }

    /** The page's key in the `Nav` stack. */
    val key: String
        get() = when (this) {
            Browser -> "proxy:browser"
            is Profile -> "proxy:$agent.${profile.id}"
        }
}

/** The Clash page, over Settings. */
fun Nav.openClash() = push("clash") { OfOneMac { ClashScreen() } }

/** A proxy's form, over a Profile detail page or Settings. */
fun Nav.openProxy(target: ProxyTarget) = push(target.key) { OfOneMac { ProxyFormView(target) } }

/** A form's state in the sample screens (no Mac): the profile's own proxy, or the shared browser going direct. */
private fun demoProxyState(target: ProxyTarget): BrowserProxyState = when (target) {
    ProxyTarget.Browser -> BrowserProxyState(fingerprint = DemoData.browserFingerprint)
    is ProxyTarget.Profile -> BrowserProxyState(proxy = target.profile.proxy, exit = target.profile.exit?.let { BrowserProxyState.Exit.Found(it) })
}

/**
 * A proxy's form (the Mac's `Proxy…` sheet and the Browser page's identity box, in one): where it is, who asks, the
 * password — sealed by the Mac before the proxy is set — and where it lets traffic out. A page: push it with
 * [openProxy].
 *
 * The typed password goes to the Mac to be sealed under its own vault key (`POST /vault/seal`, over the pinned
 * connection) and leaves the field as soon as it is sealed; it is never logged and never kept. A request that fails
 * after that has to have it typed again: the field does not hold on to it for a retry.
 */
@Composable
fun ProxyFormView(target: ProxyTarget) {
    val model = LocalAppModel.current
    val demo = LocalDemo.current
    var current by remember { mutableStateOf<ProxySetting?>(null) }
    var exit by remember { mutableStateOf<String?>(null) }
    var problem by remember { mutableStateOf<String?>(null) }
    var restartNeeded by remember { mutableStateOf(false) }
    /** The shared browser's fingerprint in a line; a profile's form has none. */
    var fingerprint by remember { mutableStateOf<String?>(null) }
    var draft by remember { mutableStateOf(ProxyDraft()) }
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    val isBrowser = target == ProxyTarget.Browser
    val none = if (isBrowser) "Direct" else "This Mac"

    fun show(state: BrowserProxyState, resetDraft: Boolean) {
        current = state.proxy
        restartNeeded = state.restartNeeded
        fingerprint = state.fingerprint
        when (val e = state.exit) {
            is BrowserProxyState.Exit.Found -> { exit = e.exit.text; problem = null }
            is BrowserProxyState.Exit.Problem -> { exit = null; problem = e.text }
            null -> { exit = null; problem = null }
        }
        val proxy = state.proxy
        if (exit == null && proxy != null) exit = ProxyText.site(proxy.server)
        if (resetDraft) draft = ProxyDraft(proxy)
    }

    fun show(profile: ProfileChoice?, said: String?, resetDraft: Boolean) {
        if (profile == null) return
        current = profile.proxy
        exit = if (profile.proxy == null) null else profile.way
        problem = said
        if (resetDraft) draft = ProxyDraft(profile.proxy)
    }

    suspend fun load() {
        val api = model.api
        if (api == null) {
            if (demo) show(demoProxyState(target), resetDraft = true)
            return
        }
        try {
            when (target) {
                ProxyTarget.Browser -> api.browserProxy()?.let { show(it, resetDraft = current == null) }
                is ProxyTarget.Profile -> show(api.profiles()[target.agent]?.profiles?.firstOrNull { it.id == target.profile.id }, null, resetDraft = current == null)
            }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            model.handle(e, api)
            error = e.message ?: e.javaClass.simpleName
        }
    }
    LaunchedEffect(model.api) { load() }

    /** One call to the Mac; said to be under way meanwhile, and what went wrong is said. */
    fun run(work: suspend (AgentSwitchAPI) -> Unit) {
        val api = model.api
        if (busy || api == null) return
        busy = true
        model.scope.launch {
            try {
                work(api)
                error = null
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                if (e is APIError.Http && e.status == 404 && e.detail == "not found") {
                    // The Mac's listener for phones does not know the route: an AgentSwitch from before proxies were a phone's.
                    error = "这台 Mac 上的 AgentSwitch 还不能从手机设代理：在 Mac 上更新 AgentSwitch"
                } else {
                    model.handle(e, api)
                    error = e.message ?: e.javaClass.simpleName
                }
            } finally {
                busy = false
            }
        }
    }

    suspend fun send(api: AgentSwitchAPI, request: ProxyRequest?) {
        when (target) {
            ProxyTarget.Browser -> show(api.setBrowserProxy(request), resetDraft = true)
            is ProxyTarget.Profile -> {
                val reply = api.setProfileProxy(target.agent, target.profile.id, request)
                show(reply.agents[target.agent]?.profiles?.firstOrNull { it.id == target.profile.id }, reply.problem, resetDraft = true)
            }
        }
    }

    suspend fun apply(api: AgentSwitchAPI) {
        val typed = draft.split()
        draft = typed
        var sealed: String? = null
        if (typed.password.isNotEmpty() && typed.site != null) {
            // Sealed by the Mac that keeps it, under its own vault key (the Mac's own screens do the same).
            sealed = api.vaultSeal(typed.password)
            // Sealed: the typed password is gone from the field, whatever the Mac answers.
            draft = draft.copy(password = "")
        }
        send(api, typed.request(sealed, current))
    }

    suspend fun check(api: AgentSwitchAPI) {
        if (target !is ProxyTarget.Profile) return
        val reply = api.checkProfileExit(target.agent, target.profile.id)
        show(reply.agents[target.agent]?.profiles?.firstOrNull { it.id == target.profile.id }, reply.problem, resetDraft = false)
    }

    val typed = draft.split()
    ProxyPage(target.title, if (target is ProxyTarget.Profile) "Profile" else "Settings", trailing = { if (busy) BrailleSpinner(Modifier.padding(end = 12.dp)) }) {
        if (error != null) {
            FormSection {
                FormRow(first = true) { ErrorText(error, { error = null }, Modifier.weight(1f)) }
            }
        }
        FormSection(
            footer = ((if (current == null) (if (isBrowser) "浏览器现在直接从这台 Mac 出去" else "这个配置现在从这台 Mac 自己的出口出去") else "") +
                "").ifEmpty { null },
        ) {
            FormRow(first = true) {
                Text("Exit", color = Theme.ink, style = plain(16), maxLines = 1)
                SelectionContainer(Modifier.weight(1f)) {
                    Text(exit ?: none, color = Theme.secondaryInk, style = mono(13), textAlign = TextAlign.End, modifier = Modifier.fillMaxWidth())
                }
            }
            fingerprint?.let { ValueRow("Fingerprint", it) }
            problem?.let { FormNote(it, Theme.waiting) }
            if (current != null && target is ProxyTarget.Profile) FormButton("Check Exit", { run { check(it) } }, enabled = !busy)
        }
        FormSection("Proxy") {
            FormRow(first = true) {
                Text("Server", color = Theme.ink, style = plain(16), maxLines = 1)
                RightField(
                    draft.server, { draft = draft.copy(server = it) }, "http://host:port", Modifier.weight(1f), style = code(13),
                    keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.None, autoCorrectEnabled = false, keyboardType = KeyboardType.Uri, imeAction = ImeAction.Next),
                    keyboardActions = KeyboardActions(onNext = { draft = draft.split() }),
                )
            }
            FormRow {
                Text("User Name", color = Theme.ink, style = plain(16), maxLines = 1)
                RightField(
                    draft.username, { draft = draft.copy(username = it) }, "None", Modifier.weight(1f),
                    keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.None, autoCorrectEnabled = false, imeAction = ImeAction.Next),
                )
            }
            FormRow {
                Text("Password", color = Theme.ink, style = plain(16), maxLines = 1)
                RightField(
                    draft.password, { draft = draft.copy(password = it) }, if (current?.sealed == true) "Kept" else "None", Modifier.weight(1f),
                    keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.None, autoCorrectEnabled = false, keyboardType = KeyboardType.Password, imeAction = ImeAction.Done),
                    visualTransformation = PasswordVisualTransformation(),
                )
            }
            typed.problem?.let { FormNote(it, Theme.failed) }
            FormButton(if (isBrowser) "Apply" else "Apply & Check", { run { apply(it) } }, enabled = !busy && typed.canApply)
            FormButton(if (isBrowser) "Direct" else "No Proxy", { run { send(it, null) } }, enabled = !busy && current != null, destructive = true)
        }
        if (restartNeeded) {
            FormSection {
                FormButton("Restart Browser", { run { show(it.restartBrowser(), resetDraft = false) } }, first = true, enabled = !busy)
            }
        }
    }
}
