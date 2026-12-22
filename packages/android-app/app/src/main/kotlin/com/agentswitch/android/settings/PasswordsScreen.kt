package com.agentswitch.android.settings

import android.app.Activity
import android.net.Uri
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.RectangleShape
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.agentswitch.android.LocalAppModel
import com.agentswitch.android.LocalNav
import com.agentswitch.android.Nav
import com.agentswitch.android.components.ErrorText
import com.agentswitch.android.demo.LocalDemo
import com.agentswitch.android.design.BarBack
import com.agentswitch.android.design.BarWord
import com.agentswitch.android.design.BrailleSpinner
import com.agentswitch.android.design.FormRow
import com.agentswitch.android.design.FormSection
import com.agentswitch.android.design.LocalLook
import com.agentswitch.android.design.PixelBox
import com.agentswitch.android.design.PixelBoxEffect
import com.agentswitch.android.design.PlainField
import com.agentswitch.android.design.Theme
import com.agentswitch.android.design.code
import com.agentswitch.android.design.colorOf
import com.agentswitch.android.design.lookShape
import com.agentswitch.android.design.mono
import com.agentswitch.android.design.plain
import com.agentswitch.android.platform.SecretClipboard
import com.agentswitch.android.platform.confirmOwner
import com.agentswitch.android.platform.rememberActivity
import com.agentswitch.android.rememberBack
import com.agentswitch.android.terminals.LookSymbol
import com.agentswitch.android.terminals.LookSymbolIcon
import com.agentswitch.kit.api.APIError
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.PasswordDraft
import com.agentswitch.kit.api.PasswordEntry
import com.agentswitch.kit.api.PasswordImport
import com.agentswitch.kit.api.PasswordPass
import com.agentswitch.kit.api.PasswordSecret
import com.agentswitch.kit.api.RoomFace
import com.agentswitch.kit.api.addPassword
import com.agentswitch.kit.api.changePassword
import com.agentswitch.kit.api.deletePassword
import com.agentswitch.kit.api.generatePassword
import com.agentswitch.kit.api.importPasswords
import com.agentswitch.kit.api.passwords
import com.agentswitch.kit.api.revealPassword
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

// 设置 › Passwords (user #233–#235: 手机上的密码本), page for page the iPhone's: the book of the Mac the phone is connected
// to — the list with its search, an entry, a new or changed one, deleting, importing a CSV. Words as the Mac's
// PasswordsPage. A password, a 2FA code or a note is fetched (`reveal`) only after the owner passed the screen lock,
// good for a minute on that entry's page; it is held in memory while shown, never written or logged. A copy leaves the
// clipboard after a minute (SecretClipboard). The window is kept out of screenshots and the app switcher while one shows.

fun Nav.openPasswords() = push("passwords") { OfOneMac { PasswordsView() } }
fun Nav.openPassword(id: String) = push("passwords/$id") { OfOneMac { PasswordDetailView(id) } }
fun Nav.openPasswordForm(id: String?) = push("passwords/form/${id ?: "new"}") { OfOneMac { PasswordFormView(id) } }

/** The list as last read, in memory only, for the Mac it is of (the list has no secrets). */
@Stable
internal object PasswordBook {
    var mac by mutableStateOf<String?>(null)
    var entries by mutableStateOf<List<PasswordEntry>?>(null)

    fun of(mac: String?): List<PasswordEntry>? = if (mac == this.mac) entries else null

    fun keep(mac: String?, list: List<PasswordEntry>) { this.mac = mac; entries = list.sortedBy { it.name.lowercase() } }

    /** One saved, one deleted: in the book of [mac] while that is the one held; never another's put away for it (review #4405). */
    fun put(mac: String?, entry: PasswordEntry) { of(mac)?.let { all -> keep(mac, all.filter { it.id != entry.id } + entry) } }

    fun drop(mac: String?, id: String) { of(mac)?.let { all -> keep(mac, all.filter { it.id != id }) } }
}

/** Made-up entries for the sample screens: never anything of a real book. */
internal val demoPasswords = listOf(
    PasswordEntry("d1", "Example", listOf("example.com"), "demo@example.com", listOf("work"), hasTotp = true, hasNote = true, length = 20),
    PasswordEntry("d2", "Example Cloud", listOf("cloud.example.com", "console.example.com"), "ops@example.com", length = 16),
    PasswordEntry("d3", "Example Mail", listOf("mail.example.com"), "demo@example.com", hasTotp = true, length = 18),
    PasswordEntry("d4", "Example Shop", listOf("shop.example.com"), "", listOf("personal"), length = 24),
)
private val demoSecret = PasswordSecret("x7#Kq2-Vn9!pLm4@Ws8e", "备用码在抽屉里", PasswordSecret.Code("482193", 21))

/** What went wrong, as the Mac says it (its `{error}`); an older Mac's missing route said as such. */
private fun said(e: Exception, listing: Boolean = false): String =
    if (listing && e is APIError.Http && e.status == 404) "这台 Mac 上的 AgentSwitch 还没有密码本：在 Mac 上更新 AgentSwitch"
    else e.message ?: e.javaClass.simpleName

/** The Mac this page is of, under the title. */
@Composable
private fun MacLine() {
    val model = LocalAppModel.current
    Text(model.profile?.name ?: "Mac", color = Theme.secondaryInk, style = mono(11), maxLines = 1, overflow = TextOverflow.Ellipsis)
}

/** One call to the Mac, `busy` meanwhile, what went wrong to `fail`; its answer to `done`, unless another Mac was chosen since. */
private fun <T> AgentSwitchAPI?.call(model: com.agentswitch.android.AppModel, setBusy: (Boolean) -> Unit, fail: (String?) -> Unit, work: suspend (AgentSwitchAPI) -> T, done: (T) -> Unit) {
    val api = this ?: return
    setBusy(true)
    model.scope.launch {
        try {
            val answer = work(api)
            if (model.isCurrent(api)) { done(answer); fail(null) }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            model.handle(e, api); fail(said(e))
        } finally {
            setBusy(false)
        }
    }
}

// MARK: - The list

@Composable
fun PasswordsView() {
    val model = LocalAppModel.current
    val nav = LocalNav.current
    val demo = LocalDemo.current
    val context = LocalContext.current
    val goBack = rememberBack()
    val mac = model.profile?.fingerprint
    var query by remember { mutableStateOf("") }
    var error by remember { mutableStateOf<String?>(null) }
    var busy by remember { mutableStateOf(false) }
    var note by remember { mutableStateOf<String?>(null) }
    var picked by remember { mutableStateOf<Uri?>(null) }

    suspend fun load() {
        val api = model.api
        if (api == null) { if (demo) PasswordBook.keep(mac, demoPasswords); return }
        try {
            val read = api.passwords()
            if (!model.isCurrent(api)) return
            PasswordBook.keep(mac, read); error = null
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            model.handle(e, api); error = said(e, listing = true)
        }
    }
    LaunchedEffect(model.api, mac) { load() }

    // Import: the system's picker, the file read as text, sent once the user said yes; no copy of it is kept.
    val pick = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri -> if (uri != null) picked = uri }
    PixelBoxEffect(picked != null, { picked = null }) {
        // Taken now: the box's closing clears `picked` before its action runs.
        val chosen = picked
        PixelBox(
            head = "导入 CSV？", tone = PixelBox.Tone.Amber,
            message = "会把文件里的密码发到这台 Mac 的密码本；同名同账号的会被替换",
            actions = listOf(PixelBox.Action("Import", PixelBox.Action.Role.Primary) {
                val uri = chosen ?: return@Action
                picked = null
                model.api.call(model, { busy = it }, { error = it }, { api ->
                    val text = context.contentResolver.openInputStream(uri)?.use { it.readBytes().toString(Charsets.UTF_8) }
                        ?: throw IllegalStateException("读不了这个文件")
                    val done: PasswordImport = api.importPasswords(text)
                    done to api.passwords()
                }) { (done, all) ->
                    note = done.said
                    PasswordBook.keep(mac, all)
                }
            }),
        )
    }

    val all = PasswordBook.of(mac)
    val shown = all?.filter { it.matches(query) }
    SettingsPage(
        "Passwords",
        onRefresh = { load() },
        subtitle = { MacLine() },
        leading = { BarBack(goBack, "Settings") },
        trailing = {
            if (busy) BrailleSpinner()
            BarWord("+", { nav.openPasswordForm(null) }, enabled = model.api != null || demo)
        },
    ) {
        PasswordSearch(query) { query = it }
        error?.let { FormSection { FormRow(first = true) { ErrorText(it, { error = null }) } } }
        note?.let { FormSection { FormRow(first = true) { Text(it, Modifier.weight(1f), color = Theme.ink, style = plain(14)) ; BarWord("OK", { note = null }) } } }
        when {
            all == null -> if (error == null) FormSection { FormRow(first = true) { BrailleSpinner() } }
            all.isEmpty() -> FormSection { FormRow(first = true) { Text("密码本还是空的，点 + 新建一条，或导入浏览器导出的 CSV", color = Theme.secondaryInk, style = plain(15)) } }
            shown.isNullOrEmpty() -> FormSection { FormRow(first = true) { Text("没有找到「${query.trim()}」", color = Theme.secondaryInk, style = plain(15)) } }
            else -> FormSection(if (shown.size == 1) "1 Item" else "${shown.size} Items") {
                for ((i, e) in shown.withIndex()) NavRow({ nav.openPassword(e.id) }, first = i == 0) { PasswordRowContent(e, Modifier.weight(1f)) }
            }
        }
        FormSection {
            FormButton("Import CSV…", { pick.launch(arrayOf("text/csv", "text/comma-separated-values", "text/plain", "application/vnd.ms-excel")) }, first = true, enabled = !busy && model.api != null)
        }
    }
}

@Composable
private fun PasswordSearch(query: String, onChange: (String) -> Unit) {
    Row(
        Modifier.fillMaxWidth().padding(top = 6.dp, bottom = 2.dp).background(Theme.raised, lookShape(10.dp)).padding(horizontal = 10.dp, vertical = 10.dp),
        horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically,
    ) {
        if (LocalLook.current.isClassic) LookSymbolIcon(LookSymbol.Magnifier, side = 16.dp, color = Theme.secondaryInk)
        else com.agentswitch.android.design.PixelIconView(com.agentswitch.kit.design.PixelIcon.searchInline, tier = com.agentswitch.kit.design.PixelIcon.Tier.Inline, color = Theme.secondaryInk)
        PlainField(query, onChange, Modifier.weight(1f), placeholder = "Search", style = plain(16),
            keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.None, autoCorrectEnabled = false))
        if (query.isNotEmpty()) Text("×", Modifier.clickable(role = Role.Button, onClickLabel = "clear") { onChange("") }.padding(horizontal = 6.dp), color = Theme.secondaryInk, style = mono(15))
    }
}

/** An entry's tile: its first letter on one of the ten face colours, the same one for the same name (the Mac's). */
@Composable
private fun PasswordTile(name: String, side: androidx.compose.ui.unit.Dp) {
    var h = 7L
    for (c in name.codePoints()) h = (h * 31 + c) and 0xFFFFFFFFL
    val color = colorOf(RoomFace(color = (h % 10).toInt()).rgb(Theme.isDark))
    val classic = LocalLook.current.isClassic
    Box(Modifier.size(side).background(color, if (classic) RoundedCornerShape(side * 0.26f) else RectangleShape), contentAlignment = Alignment.Center) {
        Text(name.take(1).uppercase(), color = Color.White, fontSize = (side.value * 0.44f).sp, fontWeight = FontWeight.SemiBold, maxLines = 1)
    }
}

@Composable
private fun PasswordRowContent(e: PasswordEntry, modifier: Modifier) {
    Row(modifier, horizontalArrangement = Arrangement.spacedBy(10.dp), verticalAlignment = Alignment.CenterVertically) {
        PasswordTile(e.name, 30.dp)
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Text(e.name, color = Theme.ink, style = plain(16), maxLines = 1, overflow = TextOverflow.Ellipsis)
            val second = listOfNotNull(e.account.ifEmpty { null }, e.sites.firstOrNull()).joinToString(" · ")
            if (second.isNotEmpty()) Text(second, color = Theme.secondaryInk, style = plain(13), maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
    }
}

// MARK: - An entry

/** While a secret is on screen: no screenshots, and a blank card in the app switcher. */
@Composable
private fun KeepOffScreenshots(on: Boolean) {
    val activity = rememberActivity()
    DisposableEffect(on, activity) {
        // Held with the lock's own (before Android 13 it keeps the window off pictures too): leaving lifts only this one.
        val window = activity?.window
        if (on && window != null) com.agentswitch.android.platform.SecureWindow.hold(window)
        onDispose { if (on && window != null) com.agentswitch.android.platform.SecureWindow.release(window) }
    }
}

/** The owner's pass on a page: passed once, good for a minute; leaving the page or the app going behind ends it. */
@Composable
private fun rememberOwnerPass(onBehind: () -> Unit): (String, () -> Unit, (String?) -> Unit) -> Unit {
    val activity = rememberActivity()
    val demo = LocalDemo.current
    val pass = remember { PasswordPass() }
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    DisposableEffect(lifecycle) {
        val watcher = LifecycleEventObserver { _, event -> if (event == Lifecycle.Event.ON_STOP) { pass.close(); onBehind() } }
        lifecycle.addObserver(watcher)
        onDispose { lifecycle.removeObserver(watcher); pass.close() }
    }
    return { title, then, fail ->
        if (pass.isOpen || demo) then()
        else confirmOwner(activity, title) { ok, why -> if (ok) { pass.passed(); then() } else fail(why) }
    }
}

@Composable
fun PasswordDetailView(id: String) {
    val model = LocalAppModel.current
    val nav = LocalNav.current
    val demo = LocalDemo.current
    val context = LocalContext.current
    val mac = model.profile?.fingerprint
    var secret by remember { mutableStateOf<PasswordSecret?>(null) }
    var showing by remember { mutableStateOf(setOf<String>()) }
    var left by remember { mutableStateOf(0) }
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    var copied by remember { mutableStateOf<String?>(null) }
    var confirmDelete by remember { mutableStateOf(false) }
    val scope = rememberCoroutineScope()
    val owner = rememberOwnerPass { secret = null; showing = emptySet() }
    val entry = PasswordBook.of(mac)?.firstOrNull { it.id == id }

    /** The secrets, fetched once the owner passed (again after a minute). */
    fun withSecret(then: (PasswordSecret) -> Unit) {
        owner("查看「${entry?.name ?: ""}」的密码", {
            val api = model.api
            if (api == null) { if (demo) { secret = demoSecret; left = demoSecret.totp?.left ?: 0; then(demoSecret) }; return@owner }
            api.call(model, { busy = it }, { error = it }, { it.revealPassword(id) }) { got ->
                secret = got; left = got.totp?.left ?: 0
                then(got)
            }
        }, { why -> error = why })
    }

    fun toggle(what: String) {
        if (what in showing) { showing = showing - what; return }
        withSecret { showing = showing + what }
    }

    fun copy(what: String) {
        withSecret { s ->
            val text = if (what == "code") s.totp?.code else s.password
            if (!text.isNullOrEmpty()) {
                SecretClipboard.copy(context, text)
                copied = if (what == "code") "两步验证码已复制，60 秒后从剪贴板清掉" else "密码已复制，60 秒后从剪贴板清掉"
            }
        }
    }

    // The 2FA code's seconds; at 0 a new one is asked for while it is shown.
    LaunchedEffect(secret, "code" in showing) {
        if (secret?.totp == null || "code" !in showing) return@LaunchedEffect
        while (true) {
            delay(1_000)
            left -= 1
            if (left <= 0) {
                val api = model.api
                if (api == null) { left = 30; continue }
                try { val got = api.revealPassword(id); secret = got; left = got.totp?.left ?: 0 } catch (e: CancellationException) { throw e } catch (e: Exception) { error = said(e); showing = showing - "code"; break }
            }
        }
    }
    LaunchedEffect(copied) { if (copied != null) { delay(4_000); copied = null } }
    KeepOffScreenshots(showing.isNotEmpty())

    PixelBoxEffect(confirmDelete, { confirmDelete = false }) {
        PixelBox(head = "删除「${entry?.name ?: ""}」？", tone = PixelBox.Tone.Red, message = "删除后无法恢复",
            actions = listOf(PixelBox.Action("Delete", PixelBox.Action.Role.Destructive) {
                if (demo && model.api == null) { PasswordBook.drop(mac, id); nav.pop(); return@Action }
                val asked = model.api
                val leave = nav.leaveLater { model.isCurrent(asked) }
                model.api.call(model, { busy = it }, { error = it }, { it.deletePassword(id) }) { PasswordBook.drop(mac, id); leave() }
            }))
    }

    ProxyPage(entry?.name ?: "Password", back = "Passwords", subtitle = { MacLine() }, trailing = {
        if (busy) BrailleSpinner()
        if (entry != null) BarWord("Edit", { nav.openPasswordForm(id) })
    }) {
        error?.let { FormSection { FormRow(first = true) { ErrorText(it, { error = null }) } } }
        if (entry == null) { FormSection { FormRow(first = true) { Text("这一条已不在密码本里", color = Theme.secondaryInk, style = plain(15)) } }; return@ProxyPage }
        Row(Modifier.padding(vertical = 12.dp), horizontalArrangement = Arrangement.spacedBy(12.dp), verticalAlignment = Alignment.CenterVertically) {
            PasswordTile(entry.name, 44.dp)
            Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Text(entry.name, color = Theme.ink, style = plain(19, FontWeight.SemiBold), maxLines = 1, overflow = TextOverflow.Ellipsis)
                entry.sites.firstOrNull()?.let { Text(it, color = Theme.secondaryInk, style = plain(13), maxLines = 1) }
            }
        }
        FormSection {
            SecretRow("Account", first = true) {
                Text(entry.account.ifEmpty { "—" }, color = if (entry.account.isEmpty()) Theme.inkDim else Theme.ink, style = plain(15), maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
            if (entry.sites.isNotEmpty()) SecretRow("Website") { Text(entry.sites.joinToString("\n"), color = Theme.ink, style = plain(15)) }
            SecretRow("Password", actions = {
                Action(if ("password" in showing) "Hide" else "Show") { toggle("password") }
                Action("Copy") { copy("password") }
            }) {
                val s = secret
                if ("password" in showing && s != null) Text(s.password, color = Theme.ink, style = code(15))
                else Text(entry.dots, color = Theme.secondaryInk, style = code(15), maxLines = 1)
            }
            if (entry.hasTotp) SecretRow("Code", actions = {
                Action(if ("code" in showing) "Hide" else "Show") { toggle("code") }
                Action("Copy") { copy("code") }
            }) {
                val c = secret?.totp
                if ("code" in showing && c != null) Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                    Text(c.code.take(3) + " " + c.code.drop(3), color = Theme.ink, style = code(17))
                    Text("${left.coerceAtLeast(0)}s", color = if (left <= 5) Theme.waiting else Theme.inkDim, style = mono(12))
                } else Text("••• •••", color = Theme.secondaryInk, style = code(17))
            }
            if (entry.hasNote) SecretRow("Note", actions = { Action(if ("note" in showing) "Hide" else "Show") { toggle("note") } }) {
                val n = secret?.note
                if ("note" in showing && n != null) Text(n, color = Theme.ink, style = plain(15)) else Text("••••••", color = Theme.secondaryInk, style = code(15))
            }
            if (entry.tags.isNotEmpty()) SecretRow("Tags") { Text(entry.tags.joinToString(", "), color = Theme.ink, style = plain(15)) }
        }
        copied?.let { Text(it, Modifier.padding(horizontal = 4.dp, vertical = 6.dp), color = Theme.secondaryInk, style = plain(13)) }
        FormSection {
            FormButton("Delete…", { confirmDelete = true }, first = true, enabled = !busy, destructive = true)
        }
    }
}

/** A row of an entry: its label above, the value, and what can be done with it at the right. */
@Composable
private fun SecretRow(label: String, first: Boolean = false, actions: @Composable androidx.compose.foundation.layout.RowScope.() -> Unit = {}, value: @Composable () -> Unit) {
    FormRow(first = first) {
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(3.dp)) {
            Text(label, color = Theme.secondaryInk, style = plain(12))
            value()
        }
        Row(horizontalArrangement = Arrangement.spacedBy(2.dp), verticalAlignment = Alignment.CenterVertically, content = actions)
    }
}

@Composable
private fun Action(word: String, onClick: () -> Unit) {
    Text(word, Modifier.clickable(role = Role.Button, onClick = onClick).padding(horizontal = 8.dp, vertical = 8.dp), color = Theme.signal, style = mono(14), maxLines = 1)
}

// MARK: - New, or Edit

/** A new entry ([id] null) or one changed: a secret left empty when editing stays as it was. */
@Composable
fun PasswordFormView(id: String?) {
    val model = LocalAppModel.current
    val nav = LocalNav.current
    val demo = LocalDemo.current
    val mac = model.profile?.fingerprint
    val entry = id?.let { i -> PasswordBook.of(mac)?.firstOrNull { it.id == i } }
    var draft by remember { mutableStateOf(entry?.let { PasswordDraft.of(it) } ?: PasswordDraft()) }
    var shown by remember { mutableStateOf<PasswordSecret?>(null) }
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    var plainPassword by remember { mutableStateOf(false) }
    val owner = rememberOwnerPass { if (shown != null) { draft = draft.copy(password = "", note = ""); shown = null; plainPassword = false } }
    KeepOffScreenshots(shown != null || plainPassword)

    val ready = draft.canSave && (entry != null || draft.password.isNotEmpty()) && !busy
    fun save() {
        if (!ready) return
        if (demo && model.api == null) { nav.pop(); return }
        val asked = model.api
        val leave = nav.leaveLater { model.isCurrent(asked) }
        model.api.call(model, { busy = it }, { error = it }, { api ->
            if (entry == null) api.addPassword(draft.created()) else api.changePassword(entry.id, draft.changes(entry, shown))
        }) { saved ->
            PasswordBook.put(mac, saved)
            leave()
        }
    }

    ProxyPage(if (entry == null) "New Password" else "Edit Password", back = if (entry == null) "Passwords" else "Password", subtitle = { MacLine() }, trailing = {
        if (busy) BrailleSpinner() else BarWord("Save", { save() }, enabled = ready, color = Theme.signal)
    }) {
        error?.let { FormSection { FormRow(first = true) { ErrorText(it, { error = null }) } } }
        val words = KeyboardOptions(capitalization = KeyboardCapitalization.None, autoCorrectEnabled = false)
        FormSection {
            FieldRow("Name", first = true) { RightField(draft.name, { draft = draft.copy(name = it) }, "Example", Modifier.weight(1f)) }
            // A site a field (the iPhone's): `Add Website` under them, one swiped left taken off while others are there.
            for ((i, site) in draft.sites.withIndex()) {
                val field: @Composable () -> Unit = {
                    FieldRow("Website") {
                        RightField(site, { v -> draft = draft.copy(sites = draft.sites.toMutableList().also { it[i] = v }) }, "example.com", Modifier.weight(1f), style = code(14),
                            keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.None, autoCorrectEnabled = false, keyboardType = KeyboardType.Uri))
                    }
                }
                if (draft.sites.size > 1) SwipeRow({ draft = draft.copy(sites = draft.sites.filterIndexed { k, _ -> k != i }) }) { field() } else field()
            }
            FormRow(onClick = { draft = draft.copy(sites = draft.sites + "") }) { Text("Add Website", color = Theme.signal, style = plain(16)) }
            FieldRow("Account") {
                RightField(draft.account, { draft = draft.copy(account = it) }, "demo@example.com", Modifier.weight(1f),
                    keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.None, autoCorrectEnabled = false, keyboardType = KeyboardType.Email))
            }
            FieldRow("Password") {
                RightField(draft.password, { draft = draft.copy(password = it) }, if (entry == null) "" else "Unchanged", Modifier.weight(1f), style = code(14),
                    keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.None, autoCorrectEnabled = false, keyboardType = KeyboardType.Password),
                    visualTransformation = if (plainPassword) androidx.compose.ui.text.input.VisualTransformation.None else PasswordVisualTransformation())
            }
            FormRow {
                Spacer(Modifier.weight(1f))
                Action("Generate") {
                    if (demo && model.api == null) { draft = draft.copy(password = demoSecret.password); plainPassword = true; return@Action }
                    model.api.call(model, { busy = it }, { error = it }, { it.generatePassword(20, true) }) { made -> draft = draft.copy(password = made); plainPassword = true }
                }
                if (entry != null && shown == null) Action("Show Current") {
                    owner("查看「${entry.name}」的密码", {
                        val api = model.api
                        if (api == null) { if (demo) { shown = demoSecret; draft = draft.copy(password = demoSecret.password, note = demoSecret.note ?: ""); plainPassword = true }; return@owner }
                        api.call(model, { busy = it }, { error = it }, { it.revealPassword(entry.id) }) { got ->
                            shown = got
                            draft = draft.copy(password = got.password, note = got.note ?: "")
                            plainPassword = true
                        }
                    }, { why -> error = why })
                }
                if (draft.password.isNotEmpty()) Action(if (plainPassword) "Hide" else "Show") { plainPassword = !plainPassword }
            }
            FieldRow("Code Key") {
                RightField(draft.totp, { draft = draft.copy(totp = it) }, if (entry == null || !entry.hasTotp) "Optional" else "Unchanged", Modifier.weight(1f), style = code(14),
                    keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.None, autoCorrectEnabled = false, keyboardType = KeyboardType.Password),
                    visualTransformation = PasswordVisualTransformation())
            }
            FormRow {
                Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    Text("Note", color = Theme.ink, style = plain(16))
                    PlainField(draft.note, { draft = draft.copy(note = it) }, Modifier.fillMaxWidth(),
                        placeholder = if (entry == null || !entry.hasNote || shown != null) "Optional" else "Unchanged", style = plain(15), singleLine = false, keyboardOptions = words)
                }
            }
            FieldRow("Tags") { RightField(draft.tags, { draft = draft.copy(tags = it) }, "work, personal", Modifier.weight(1f), keyboardOptions = words) }
        }
        Text("标签可以填多个，用逗号或空格隔开" + if (entry != null) "，密码、两步验证密钥和备注留空就不改" else "",
            Modifier.padding(horizontal = 4.dp, vertical = 6.dp), color = Theme.secondaryInk, style = plain(13))
    }
}

@Composable
private fun FieldRow(label: String, first: Boolean = false, field: @Composable androidx.compose.foundation.layout.RowScope.() -> Unit) {
    FormRow(first = first) {
        Text(label, color = Theme.ink, style = plain(16))
        Spacer(Modifier.width(8.dp))
        field()
    }
}
