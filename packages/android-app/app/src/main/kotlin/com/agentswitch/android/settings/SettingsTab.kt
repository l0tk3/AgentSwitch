package com.agentswitch.android.settings

import android.content.Intent
import android.net.Uri
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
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
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import com.agentswitch.android.BuildConfig
import com.agentswitch.android.LocalAppModel
import com.agentswitch.android.LocalSettings
import com.agentswitch.android.demo.DemoData
import com.agentswitch.android.demo.DemoSettingsRoute
import com.agentswitch.android.demo.LocalDemo
import com.agentswitch.android.demo.LocalDemoScreen
import com.agentswitch.android.design.BarBack
import com.agentswitch.android.design.BarWord
import com.agentswitch.android.design.BrailleSpinner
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
import com.agentswitch.android.design.lookWord
import com.agentswitch.android.design.mono
import com.agentswitch.android.design.plain
import com.agentswitch.android.platform.AndroidAppUpdater
import com.agentswitch.android.platform.AppLock
import com.agentswitch.android.platform.rememberActivity
import com.agentswitch.android.rememberBack
import com.agentswitch.android.terminals.LookSymbol
import com.agentswitch.android.terminals.LookSymbolIcon
import com.agentswitch.android.terminals.RecordTextSize
import com.agentswitch.kit.api.ClashView
import com.agentswitch.kit.api.FileSize
import com.agentswitch.kit.api.ReleaseUpdateInfo
import com.agentswitch.kit.api.clash
import com.agentswitch.kit.api.roomSettings
import kotlinx.coroutines.CancellationException
import com.agentswitch.kit.connection.ConnectionPhase
import com.agentswitch.kit.connection.ConnectionState
import com.agentswitch.kit.design.AppTheme
import com.agentswitch.kit.design.HolidayTheme
import com.agentswitch.kit.design.InterfaceLook
import com.agentswitch.kit.design.PaletteCatalog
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
            // Rooms on Mac / Rooms & Topics / About subpages (Batch 1C).
            "roomsettings", "roomsettingsoff", "roomsettingsold" -> open(SettingsRoute.RoomsOnMac)
            "macapp", "macappchangelog" -> open(SettingsRoute.MacApp)
            "settingstopics" -> open(SettingsRoute.RoomsAndTopics)
            "edgesettings" -> open(SettingsRoute.EdgeTools)
            "about" -> open(SettingsRoute.About)
            // Appearance › Color Palettes, Customizer & Holiday Themes (#5564).
            "palettelight" -> open(SettingsRoute.PalettePicker(dark = false))
            "palettedark" -> open(SettingsRoute.PalettePicker(dark = true))
            "palettecustom" -> open(SettingsRoute.CustomPaletteEditor(dark = false))
            "palettecustomdark" -> open(SettingsRoute.CustomPaletteEditor(dark = true))
            "holidays" -> open(SettingsRoute.HolidayThemes)
            // About › 开源许可, and the Apache License's text.
            "licenses" -> open(SettingsRoute.Licenses)
            "storage", "storagecleared" -> open(SettingsRoute.Storage)
            "storageroom" -> { open(SettingsRoute.Storage); open(SettingsRoute.StorageRoom(com.agentswitch.android.demo.DemoStorage.report.rooms[0], model.session)) }
            "safeguardrewind" -> open(SettingsRoute.SafeguardRewind)
            "license" -> { open(SettingsRoute.Licenses); open(SettingsRoute.LicenseText("Apache-2.0")) }
        }
    }

    // Load Clash status and Mac room settings while connected (refreshing on return to Settings tab).
    val api = model.api
    var clash by remember(api, demo) { mutableStateOf<ClashView?>(if (demo) ClashDemo.view() else null) }
    suspend fun loadClash(from: com.agentswitch.kit.api.AgentSwitchAPI): ClashView? = try {
        from.clash()
    } catch (e: CancellationException) {
        throw e
    } catch (_: Exception) {
        clash
    }
    val idle = proxyNav.isEmpty
    LaunchedEffect(api, idle) {
        if (api != null && idle) clash = loadClash(api)
    }
    if (connected || demo) LoadMacRooms()
    val roomSettings = model.roomSettings

    PixelBoxEffect(confirmForget, { confirmForget = false }) {
        PixelBox(
            head = "移除「${model.profile?.name ?: "Mac"}」？", tone = PixelBox.Tone.Red,
            message = if (model.macs.servers.size > 1) "将切换到其他已配对的 Mac" else "之后需要重新扫码配对",
            actions = listOf(PixelBox.Action("Remove", PixelBox.Action.Role.Destructive) { model.forget() }),
        )
    }

    // The settings' list (Batch 1C, aligned with iOS): Current Mac → This Mac → Appearance → This Phone → Storage & About → Remove.
    val refresh: (suspend () -> Unit)? = if (api != null) ({
        clash = loadClash(api)
        model.profile?.fingerprint?.let { mac -> roomSettings.load(mac) { api.roomSettings() } }
    }) else null
    SettingsPage("Settings", tab = true, onRefresh = refresh) {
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
        if (connected) {
            FormSection("This Mac") {
                NavRow("Passwords", first = true, monoValue = false) { proxyNav.openPasswords() }
                NavRow("Profiles", monoValue = false) { proxyNav.openProfiles() }
                clash?.let { c ->
                    NavRow(
                        "Clash",
                        value = c.word,
                        valueColor = if (c.todo.isEmpty()) Theme.secondaryInk else Theme.waiting,
                    ) { proxyNav.openClash() }
                }
                if (!roomSettings.unsupported && (roomSettings.settings != null || roomSettings.problem != null)) {
                    NavRow("Rooms on Mac", monoValue = false) { open(SettingsRoute.RoomsOnMac) }
                }
                NavRow("Mac App", monoValue = false) { open(SettingsRoute.MacApp) }
            }
        }
        AppearanceSection(open)
        FormSection("This Phone") {
            NavRow("Rooms & Topics", first = true, monoValue = false) { open(SettingsRoute.RoomsAndTopics) }
            NavRow(
                "Alerts & Voice",
                value = if (model.feedback.sound || model.feedback.voiceMode) "On" else "Muted",
            ) { open(SettingsRoute.AlertsAndVoice) }
            val edgePending = model.edge.snapshot.pendingJobs.size + model.edge.remoteLocalApprovals.size
            val enabledNodes = model.edge.enabledNodeCount(model.macs.servers)
            NavRow(
                "Edge Tools",
                value = when {
                    edgePending > 0 -> "$edgePending pending"
                    enabledNodes == 1 -> "1 Node"
                    enabledNodes > 1 -> "$enabledNodes Nodes"
                    else -> "Off"
                },
                valueColor = if (edgePending > 0) Theme.waiting else Theme.secondaryInk,
            ) { open(SettingsRoute.EdgeTools) }
            ToggleRow("Unlock with ${lock.biometryName}", lock.enabled) { lock.setEnabled(it, activity) }
            lock.lastError?.let { NoteRow(it, color = Theme.failed) }
        }
        FormSection("Storage & About") {
            NavRow("Storage", first = true, monoValue = false) { model.storage.opened(); open(SettingsRoute.Storage) }
            val appUpdateVersion = if (demo) null else model.appUpdater.availableVersion
            NavRow(
                "About",
                value = appUpdateVersion?.let { "v$it" },
                valueColor = if (appUpdateVersion != null) Theme.signal else Theme.secondaryInk,
                monoValue = appUpdateVersion != null,
            ) { open(SettingsRoute.About) }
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
private fun AppearanceSection(open: (SettingsRoute) -> Unit) {
    val settings = LocalSettings.current
    val look = LocalLook.current
    val looks = InterfaceLook.entries
    val themes = AppTheme.entries
    val lightTokens = remember(look, settings.lightPalette, settings.customLightPalette) {
        PaletteCatalog.resolve(
            look = look, dark = false,
            lightId = settings.lightPalette, customLight = settings.customLightPalette,
            activeHoliday = HolidayTheme.None, decorationsOnly = true,
        )
    }
    val darkTokens = remember(look, settings.darkPalette, settings.customDarkPalette) {
        PaletteCatalog.resolve(
            look = look, dark = true,
            darkId = settings.darkPalette, customDark = settings.customDarkPalette,
            activeHoliday = HolidayTheme.None, decorationsOnly = true,
        )
    }
    val currentDark = Theme.isDark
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
            val classic = look.isClassic
            Text("Text Size", Modifier.weight(1f), color = Theme.ink, style = if (classic) plain(16) else mono(14))
            Text(if (step == 0) "Default" else if (step > 0) "+$step" else "$step", color = Theme.secondaryInk, style = if (classic) plain(16) else mono(13))
            Stepper({ set(step - 1) }, { set(step + 1) }, step > RecordTextSize.steps.first, step < RecordTextSize.steps.last)
        }
        FormRow(onClick = { open(SettingsRoute.PalettePicker(dark = false)) }) {
            Text("Light Palette", Modifier.weight(1f), color = Theme.ink, style = plain(16), maxLines = 1)
            PaletteSwatchChip(lightTokens, size = 20.dp)
            Text(settings.lightPalette.label, color = Theme.secondaryInk, style = mono(13), maxLines = 1)
            Chevron()
        }
        FormRow(onClick = { open(SettingsRoute.PalettePicker(dark = true)) }) {
            Text("Dark Palette", Modifier.weight(1f), color = Theme.ink, style = plain(16), maxLines = 1)
            PaletteSwatchChip(darkTokens, size = 20.dp)
            Text(settings.darkPalette.label, color = Theme.secondaryInk, style = mono(13), maxLines = 1)
            Chevron()
        }
        NavRow("Customize Colors…", monoValue = false) { open(SettingsRoute.CustomPaletteEditor(dark = currentDark)) }
        NavRow(
            label = "Holiday Themes",
            value = if (settings.activeHoliday == HolidayTheme.None) "Off" else settings.activeHoliday.displayName,
            valueColor = if (settings.activeHoliday == HolidayTheme.None) Theme.secondaryInk else Theme.signal,
        ) { open(SettingsRoute.HolidayThemes) }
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

/** Settings › This Mac › Mac App page (Batch 1C, #5920 release changelog sheet). */
@Composable
internal fun MacAppPage() {
    val demo = LocalDemo.current
    val screen = LocalDemoScreen.current
    var changelog by remember {
        mutableStateOf(if (demo && BuildConfig.DEBUG && screen == "macappchangelog") DemoData.releaseUpdate else null)
    }
    Box(Modifier.fillMaxSize()) {
        SettingsPage("Mac App", leading = { BarBack(rememberBack(), "Settings") }) {
            MacAppSection(onShowChangelog = { changelog = it })
        }
        changelog?.let { rel ->
            ReleaseChangelogSheet(rel, onDismiss = { changelog = null })
        }
    }
}

/** Settings › This Phone › Rooms & Topics page (Batch 1C). */
@Composable
internal fun RoomsAndTopicsPage() {
    SettingsPage("Rooms & Topics", leading = { BarBack(rememberBack(), "Settings") }) {
        RoomsSection()
    }
}

/** Settings › This Phone › Alerts & Voice page (Batch 1C). */
@Composable
internal fun AlertsAndVoicePage(open: (SettingsRoute) -> Unit) {
    SettingsPage("Alerts & Voice", leading = { BarBack(rememberBack(), "Settings") }) {
        FeedbackSection(open)
    }
}

/** Settings › Storage & About › About page: build version, GitHub Release self-update, and open-source licenses. */
@Composable
internal fun AboutPage(open: (SettingsRoute) -> Unit) {
    val model = LocalAppModel.current
    val updater = model.appUpdater
    val demo = LocalDemo.current
    val classic = LocalLook.current.isClassic
    val context = LocalContext.current
    var changelog by remember { mutableStateOf<ReleaseUpdateInfo?>(null) }

    if (!demo) {
        LifecycleEventEffect(Lifecycle.Event.ON_RESUME) {
            updater.onResume()
        }
    }

    fun openExternalUrl(url: String) {
        if (!url.startsWith("https://github.com/")) return
        try {
            context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        } catch (_: Exception) {
        }
    }

    Box(Modifier.fillMaxSize()) {
        SettingsPage("About", leading = { BarBack(rememberBack(), "Settings") }) {
            FormSection("About") {
                LabeledRow("Version", "${BuildConfig.VERSION_NAME} (${BuildConfig.VERSION_CODE})", first = true)
                if (!demo) {
                    val offer = updater.offer
                    val withoutApk = updater.releaseWithoutApk
                    val availVersion = updater.availableVersion
                    if (availVersion != null) {
                        val changelogData = updater.changelogInfo()
                        FormRow {
                            Text("Available", Modifier.weight(1f), color = Theme.ink, style = plain(16))
                            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                Text("v$availVersion", color = Theme.ink, style = mono(13, FontWeight.Medium))
                                if (changelogData != null) {
                                    Text("·", color = Theme.inkDim, style = mono(12))
                                    Text(
                                        lookWord("Changelog"),
                                        Modifier.clickable(remember { MutableInteractionSource() }, null, role = Role.Button, onClickLabel = "View changelog") {
                                            changelog = changelogData
                                        }.padding(vertical = 4.dp),
                                        color = Theme.signal,
                                        style = if (classic) plain(14, FontWeight.Medium) else mono(13, FontWeight.Medium),
                                        maxLines = 1,
                                    )
                                }
                            }
                        }
                    }

                    when (updater.phase) {
                        AndroidAppUpdater.Phase.Downloading -> {
                            val p = updater.progress
                            val label = when {
                                p?.percent != null -> "Downloading v${availVersion ?: ""} · ${p.percent}%"
                                else -> "Downloading v${availVersion ?: ""}…"
                            }
                            FormRow {
                                Text(label, Modifier.weight(1f), color = Theme.secondaryInk, style = plain(15))
                                BrailleSpinner(color = Theme.secondaryInk)
                                BarWord("Cancel", { updater.cancelDownload() })
                            }
                        }
                        AndroidAppUpdater.Phase.Verifying -> {
                            FormRow {
                                Text("Verifying v${availVersion ?: ""}…", Modifier.weight(1f), color = Theme.secondaryInk, style = plain(15))
                                BrailleSpinner(color = Theme.secondaryInk)
                            }
                        }
                        AndroidAppUpdater.Phase.Ready -> {
                            val version = updater.stagedVersion ?: availVersion ?: ""
                            if (updater.signatureMismatch) {
                                NoteRow(
                                    "Signature differs from this build (e.g. debug → release). Uninstall this build first (this clears paired Macs and local data), then install v$version from GitHub Releases.",
                                    color = Theme.waiting,
                                )
                                offer?.releaseUrl?.let { url ->
                                    ActionRow("View on GitHub", color = Theme.signal) { openExternalUrl(url) }
                                }
                            } else {
                                FormRow(onClick = if (updater.installing) null else ({ updater.install() })) {
                                    Text(
                                        if (updater.installing) "Preparing v$version…" else "Install v$version",
                                        Modifier.weight(1f),
                                        color = if (updater.installing) Theme.secondaryInk else Theme.signal,
                                        style = if (classic) plain(16, FontWeight.Medium) else mono(14, FontWeight.Medium),
                                    )
                                    if (updater.installing) BrailleSpinner(color = Theme.secondaryInk)
                                }
                            }
                        }
                        AndroidAppUpdater.Phase.NeedsInstallPermission -> {
                            val version = updater.stagedVersion ?: availVersion ?: ""
                            FormRow(onClick = { updater.openInstallPermissionSettings() }) {
                                Text(
                                    "Allow App Installs",
                                    Modifier.weight(1f),
                                    color = Theme.signal,
                                    style = if (classic) plain(16, FontWeight.Medium) else mono(14, FontWeight.Medium),
                                )
                            }
                            NoteRow("Enable 'Allow from this source' for AgentSwitch, then return here to install v$version.")
                        }
                        AndroidAppUpdater.Phase.Available -> {
                            if (offer != null) {
                                val sizeSuffix = offer.apkSize?.let { " · ${FileSize.short(it)}" }.orEmpty()
                                FormRow(onClick = { updater.download() }) {
                                    Text(
                                        "Download v${offer.version}$sizeSuffix",
                                        Modifier.weight(1f),
                                        color = Theme.signal,
                                        style = if (classic) plain(16, FontWeight.Medium) else mono(14, FontWeight.Medium),
                                    )
                                }
                            }
                        }
                        AndroidAppUpdater.Phase.ReleaseWithoutApk -> {
                            if (withoutApk != null) {
                                NoteRow("v${withoutApk.version} does not include an Android APK asset.")
                                ActionRow("View on GitHub", color = Theme.signal) { openExternalUrl(withoutApk.releaseUrl) }
                            }
                        }
                        else -> Unit
                    }

                    if (updater.phase != AndroidAppUpdater.Phase.Downloading && updater.phase != AndroidAppUpdater.Phase.Verifying && !updater.installing) {
                        val checking = updater.phase == AndroidAppUpdater.Phase.Checking
                        FormRow(onClick = if (checking) null else ({ updater.check(manual = true) })) {
                            Text("Check for Updates", Modifier.weight(1f), color = Theme.ink, style = plain(16))
                            when {
                                checking -> BrailleSpinner(color = Theme.secondaryInk)
                                updater.phase == AndroidAppUpdater.Phase.UpToDate -> Text("Up to date", color = Theme.secondaryInk, style = mono(12))
                            }
                        }
                    }

                    updater.error?.let { NoteRow(it, color = Theme.failed) }
                }
                NavRow("Open Source Licenses", monoValue = false) { open(SettingsRoute.Licenses) }
            }
        }
        changelog?.let { rel ->
            ReleaseChangelogSheet(rel, onDismiss = { changelog = null })
        }
    }
}
