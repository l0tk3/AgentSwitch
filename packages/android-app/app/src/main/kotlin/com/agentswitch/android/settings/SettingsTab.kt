package com.agentswitch.android.settings

import androidx.compose.ui.layout.positionInParent
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import com.agentswitch.android.BuildConfig
import com.agentswitch.android.LocalAppModel
import com.agentswitch.android.LocalSettings
import com.agentswitch.android.demo.DemoData
import com.agentswitch.android.demo.DemoSettingsRoute
import com.agentswitch.android.design.dithered
import com.agentswitch.android.demo.LocalDemo
import com.agentswitch.android.demo.LocalDemoScreen
import com.agentswitch.android.design.FormRow
import com.agentswitch.android.design.FormSection
import com.agentswitch.android.design.LabeledRow
import com.agentswitch.android.design.LocalLook
import com.agentswitch.android.design.PixelBox
import com.agentswitch.android.design.PixelBoxEffect
import com.agentswitch.android.design.PixelIconView
import com.agentswitch.android.design.PixelMarkView
import com.agentswitch.android.design.PixelSprite
import com.agentswitch.android.design.Theme
import com.agentswitch.android.design.mono
import com.agentswitch.android.design.plain
import com.agentswitch.android.platform.AppLock
import com.agentswitch.android.platform.rememberActivity
import com.agentswitch.android.terminals.LookSymbol
import com.agentswitch.android.terminals.LookSymbolIcon
import com.agentswitch.android.terminals.RecordTextSize
import com.agentswitch.kit.connection.ConnectionPhase
import com.agentswitch.kit.connection.ConnectionState
import com.agentswitch.kit.design.AppTheme
import com.agentswitch.kit.design.InterfaceLook
import com.agentswitch.kit.design.PixelArt
import com.agentswitch.kit.design.PixelIcon

/**
 * Everything behind the gear (app-v0 §5, docs/ui-v0.md): the Mac and its connection on top; the look (Appearance,
 * docs/ui-v0.md §8); the proxies (Clash, the browser's, each profile's; docs/clash-v0.md §9); sounds and reading; the
 * Mac app's new version; the app lock; About (the version, the open-source licenses); re-pairing. Rows carry no icons;
 * footers are one sentence.
 */
@Composable
fun SettingsTab() {
    val model = LocalAppModel.current
    val settings = LocalSettings.current
    val open = rememberOpen()
    val lock = remember { AppLock.of(settings) }
    val activity = rememberActivity()
    val connected = model.connection is ConnectionState.Connected
    var confirmForget by remember { mutableStateOf(false) }
    val demo = LocalDemo.current
    val screen = LocalDemoScreen.current

    val proxyNav = com.agentswitch.android.LocalNav.current
    // The demo screens open straight onto the pages they are about.
    LaunchedEffect(Unit) {
        if (!demo) return@LaunchedEffect
        for (r in DemoData.settingsPath(screen)) when (r) {
            DemoSettingsRoute.Mac -> open(SettingsRoute.Mac)
            DemoSettingsRoute.Sessions -> open(SettingsRoute.Sessions)
            is DemoSettingsRoute.Session -> open(SettingsRoute.Session(r.summary))
            // The proxies' pages are opened the way their rows open them (ProxiesSection.kt).
            DemoSettingsRoute.Clash -> proxyNav.openClash()
            DemoSettingsRoute.ProxyBrowser -> proxyNav.openProxy(ProxyTarget.Browser)
            is DemoSettingsRoute.ProxyProfile -> proxyNav.openProxy(ProxyTarget.Profile(r.agent, r.profile))
            else -> Unit // the proxies' pages are theirs
        }
        // Profiles (ProfilesScreen.kt): the list, an older Codex profile, a key profile through a relay.
        when (screen) {
            "profiles" -> proxyNav.openProfiles()
            "profile" -> { proxyNav.openProfiles(); proxyNav.openProfile("codex", "c0dex00002") }
            "keyprofile" -> { proxyNav.openProfiles(); proxyNav.openProfile("codex", "c0dex00001") }
            // The password book, with made-up entries only.
            "passwords" -> { PasswordBook.keep(model.profile?.fingerprint, demoPasswords); proxyNav.openPasswords() }
            "password" -> { PasswordBook.keep(model.profile?.fingerprint, demoPasswords); proxyNav.openPasswords(); proxyNav.openPassword("d1") }
            "passwordedit" -> { PasswordBook.keep(model.profile?.fingerprint, demoPasswords); proxyNav.openPasswords(); proxyNav.openPassword("d1"); proxyNav.openPasswordForm("d1") }
            // About › 开源许可, and the Apache License's text.
            "licenses" -> open(SettingsRoute.Licenses)
            "storage", "storagecleared" -> open(SettingsRoute.Storage)
            "storageroom" -> { open(SettingsRoute.Storage); open(SettingsRoute.StorageRoom(com.agentswitch.android.demo.DemoStorage.report.rooms[0], model.session)) }
            "safeguardrewind" -> open(SettingsRoute.SafeguardRewind)
            "license" -> { open(SettingsRoute.Licenses); open(SettingsRoute.LicenseText("Apache-2.0")) }
        }
    }

    PixelBoxEffect(confirmForget, { confirmForget = false }) {
        PixelBox(
            head = "移除「${model.profile?.name ?: "Mac"}」？", tone = PixelBox.Tone.Red,
            message = if (model.macs.servers.size > 1) "将切换到其他已配对的 Mac" else "之后需要重新扫码配对",
            actions = listOf(PixelBox.Action("Remove", PixelBox.Action.Role.Destructive) { model.forget() }),
        )
    }

    // The `proxies` sample screen is about a section far down the page: it opens scrolled to it (SettingsView.swift).
    val scroll = rememberScrollState()
    var proxiesTop by remember { mutableStateOf(0) }
    LaunchedEffect(proxiesTop) { if (demo && screen == "proxies" && proxiesTop > 0) scroll.scrollTo((proxiesTop - 600).coerceAtLeast(0)) }
    SettingsPage("Settings", tab = true, scroll = scroll) {
        val current = model.profile
        if (current != null) {
            val others = model.macs.servers.filter { it.fingerprint != current.fingerprint }
            FormSection {
                FormRow(first = true, onClick = { open(SettingsRoute.Mac) }) {
                    MacHeader(Modifier.weight(1f))
                    if (LocalLook.current.isClassic) LookSymbolIcon(LookSymbol.ChevronRight, side = 13.dp, color = Theme.inkDim, bold = true)
                    else PixelIconView(PixelIcon.chevronRight, tier = PixelIcon.Tier.Micro, color = Theme.inkDim)
                }
                for (mac in others) FormRow(onClick = { model.switchTo(mac.fingerprint) }) {
                    Text(mac.name, Modifier.weight(1f), color = Theme.ink, style = plain(16), maxLines = 1)
                    Text("Switch", color = Theme.secondaryInk, style = mono(13))
                }
                ActionRow("Add Mac") { model.addingMac = true }
            }
        }
        AppearanceSection()
        RoomsSection()
        if (connected || demo) MacRoomsSection(open)
        // Profiles (user #888: 在移动设备上管理配置): each agent's, and what each has installed (ProfilesScreen.kt).
        if (connected) FormSection {
            NavRow("Profiles", first = true, monoValue = false) { proxyNav.openProfiles() }
            // The Mac's password book (user #233–#235: 手机上的密码本; PasswordsScreen.kt).
            NavRow("Passwords", monoValue = false) { proxyNav.openPasswords() }
        }
        if (connected) Column(Modifier.onGloballyPositioned { proxiesTop = it.positionInParent().y.toInt() }) { ProxiesSection() }
        // What the Mac and this phone keep, and clearing it (user #1032; StorageScreen.kt).
        FormSection { NavRow("Storage", first = true, monoValue = false) { model.storage.opened(); open(SettingsRoute.Storage) } }
        FeedbackSection(open)
        // Each Mac's own: the version waiting on one, and its going in, are not said of another (lead #4416).
        if (connected) OfOneMac { MacAppSection() }
        FormSection("Security") {
            ToggleRow("Unlock with ${lock.biometryName}", lock.enabled, first = true) { lock.setEnabled(it, activity) }
            lock.lastError?.let { NoteRow(it, color = Theme.failed) }
        }
        // About (#1124): this build's version, and the open-source libraries it carries with their licenses.
        FormSection("About") {
            LabeledRow("Version", "${BuildConfig.VERSION_NAME} (${BuildConfig.VERSION_CODE})", first = true)
            NavRow("开源许可", monoValue = false) { open(SettingsRoute.Licenses) }
        }
        if (current != null) {
            FormSection {
                ActionRow("Remove This Mac", first = true, color = Theme.failed) { confirmForget = true }
            }
        }
    }
}

/**
 * Appearance (docs/ui-v0.md §8, 2026-10-04): `Pixel`, the look of §7 and the default, or `Classic`, a standard app's.
 * Kept on this phone (the Mac keeps its own; the user: 设置各记各的) and in force at once: the root draws everything again
 * in the look chosen, this page staying open.
 */
@Composable
private fun AppearanceSection() {
    val settings = LocalSettings.current
    val looks = InterfaceLook.entries
    val themes = AppTheme.entries
    // The conversation's text (2026-10-08, user: 手机上没有调整字体大小的地方). Kept as the terminal page reads it.
    var step by remember { mutableIntStateOf(settings.float(RecordTextSize.key, 0f).toInt().coerceIn(RecordTextSize.steps)) }
    fun set(next: Int) { step = next.coerceIn(RecordTextSize.steps); settings.putFloat(RecordTextSize.key, step.toFloat()) }
    FormSection(
        "Appearance",
    ) {
        FormRow(first = true) {
            Segmented(looks.map { it.label }, looks.indexOf(settings.look), { settings.chooseLook(looks[it]) })
        }
        FormRow {
            Segmented(themes.map { it.label }, themes.indexOf(settings.theme), { settings.chooseTheme(themes[it]) })
        }
        FormRow {
            val classic = LocalLook.current.isClassic
            Text("Text Size", Modifier.weight(1f), color = Theme.ink, style = if (classic) plain(16) else mono(14))
            Text(if (step == 0) "Default" else if (step > 0) "+$step" else "$step", color = Theme.secondaryInk, style = if (classic) plain(16) else mono(13))
            Stepper({ set(step - 1) }, { set(step + 1) }, step > RecordTextSize.steps.first, step < RecordTextSize.steps.last)
        }
    }
}

/**
 * Rooms › 话题入口 (user #833; the Mac's Settings › Channels): where the followed topics are found — the rooms list's
 * Topics row, a room's 话题 button, or both (the first). Kept on this phone.
 */
@Composable
private fun RoomsSection() {
    val settings = LocalSettings.current
    val classic = LocalLook.current.isClassic
    FormSection("Rooms", footer = "话题入口：群列表最上面的 Topics，和群顶部的「话题」按钮") {
        com.agentswitch.kit.api.RoomTopicEntry.entries.forEachIndexed { i, entry ->
            val on = settings.topicEntry == entry
            FormRow(first = i == 0, onClick = { settings.chooseTopicEntry(entry) }) {
                if (!classic) Text(if (on) "<x>" else "< >", color = if (on) Theme.signal else Theme.inkDim, style = mono(13, if (on) FontWeight.SemiBold else FontWeight.Normal))
                Text(entry.word, Modifier.weight(1f), color = Theme.ink, style = plain(16))
                if (classic && on) Text("✓", color = Theme.signal, style = plain(16, FontWeight.SemiBold))
            }
        }
    }
}

/** The paired Mac on top of Settings: its name and how it is reached right now, in the connection line's words. */
@Composable
private fun MacHeader(modifier: Modifier) {
    val model = LocalAppModel.current
    val phase = model.connectionPhase
    val color = when (phase) {
        is ConnectionPhase.Connected -> Theme.done
        is ConnectionPhase.Slow, ConnectionPhase.WaitingForNetwork, ConnectionPhase.Lost -> Theme.waiting
        ConnectionPhase.Connecting, is ConnectionPhase.Updating -> Theme.secondaryInk
        ConnectionPhase.Unpaired, ConnectionPhase.CertificateChanged -> Theme.failed
    }
    Row(modifier.padding(vertical = Theme.Space.xs), horizontalArrangement = Arrangement.spacedBy(Theme.Space.m), verticalAlignment = Alignment.CenterVertically) {
        // The app's mark, with depth: lit while connected, dithered while not.
        PixelMarkView(if (model.connection.endpoint == null) PixelArt.MarkState.Off else PixelArt.MarkState.Idle, pixel = 3.dp)
        Column(verticalArrangement = Arrangement.spacedBy(3.dp)) {
            Text(model.profile?.name ?: "Mac", color = Theme.ink, style = plain(17, FontWeight.SemiBold), maxLines = 1)
            Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
                PixelSprite(PixelArt.square, pixel = 2.dp, color = color)
                Text(phase.text, color = Theme.secondaryInk, style = mono(12), maxLines = 1)
            }
        }
    }
}

/**
 * Alerts & Voice (assistant-v0 §3, §4): sounds, haptics, sounding with the silent switch on, reading replies aloud and
 * the reading voice. Where the iPhone has its Live Activity row: Follow in Background (FollowService), which is that
 * and what keeps notifications coming after the app left the screen.
 */
@Composable
private fun FeedbackSection(open: (SettingsRoute) -> Unit) {
    val model = LocalAppModel.current
    val feedback = model.feedback
    val follower = model.follower
    FormSection("Alerts & Voice") {
        ToggleRow("Sound", feedback.sound, first = true) { feedback.chooseSound(it) }
        ToggleRow("Haptics", feedback.haptics) { feedback.chooseHaptics(it) }
        ToggleRow("Sound in Silent Mode", feedback.audibleInSilent, enabled = feedback.sound) { feedback.chooseAudibleInSilent(it) }
        ToggleRow("Read Aloud", feedback.voiceMode) { feedback.chooseVoiceMode(it) }
        if (follower != null) ToggleRow("Follow in Background", follower.enabled) { follower.choose(it); model.syncLive() }
        NavRow("Voice", monoValue = false) { open(SettingsRoute.Voice) }
    }
}
