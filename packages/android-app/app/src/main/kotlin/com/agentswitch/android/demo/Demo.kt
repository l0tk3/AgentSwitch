package com.agentswitch.android.demo

import androidx.compose.foundation.text.input.setTextAndPlaceCursorAtEnd
import androidx.compose.runtime.staticCompositionLocalOf
import com.agentswitch.android.AppModel
import com.agentswitch.android.MainTab
import com.agentswitch.android.files.FilesStore
import com.agentswitch.android.terminals.ReplyDrafts
import com.agentswitch.kit.api.MacPick
import com.agentswitch.kit.api.APIEndpoint
import com.agentswitch.kit.api.EndpointKind
import com.agentswitch.kit.api.ProfileChoice
import com.agentswitch.kit.api.ProfileChoices
import com.agentswitch.kit.api.ProfileColor
import com.agentswitch.kit.connection.ConnectionManager
import com.agentswitch.kit.connection.ConnectionProgress
import com.agentswitch.kit.connection.ConnectionState
import com.agentswitch.kit.connection.LinkSignals
import com.agentswitch.kit.connection.ProbeOutcome
import com.agentswitch.kit.connection.ProbeReport
import com.agentswitch.kit.pairing.PairedMacs
import com.agentswitch.kit.pairing.PairingPayload
import com.agentswitch.kit.pairing.ServerProfile
import com.agentswitch.kit.storage.MemoryTokenVault

/**
 * The sample screen a debug build was started on (the iPhone's `-uiDemo YES -uiDemoScreen <name>`; here
 * `--ez uiDemo true --es uiDemoScreen <name>`): null in the real app. A page reads it to open in the state the
 * screen's name asks for (a menu open, a search typed) — never to change what it does with a real Mac.
 */
val LocalDemoScreen = staticCompositionLocalOf<String?> { null }

/**
 * `--ez uiDemoOpenTools true` (the iPhone's `-uiDemoOpenTools YES`): every tool call and every fold of calls on a task
 * page starts open, for looking at the screen (docs/ui-v0.md §5).
 */
val LocalDemoOpenTools = staticCompositionLocalOf { false }

/**
 * `--es uiDemoScroll route` (the iPhone's `-uiDemoScroll route`, with `mac` or `offlinemac`): the Mac page opens
 * scrolled to the end of troubleshooting with the common causes open — a screenshot cannot scroll by hand.
 */
val LocalDemoScroll = staticCompositionLocalOf<String?> { null }

/** Whether this is a sample screen at all (no Mac, no network), also when no screen was named. */
val LocalDemo = staticCompositionLocalOf { false }

object Demo {
    /**
     * The sample screens' state: a paired Mac, the demo terminals and sessions, no network. `offline`: the Mac has not
     * answered for three tries in a row, the last route choice found nothing. `link` (user #2488): the connection
     * line's — `nonetwork` (the phone has none), `connecting`, `updating` (an address chosen, nothing answered yet),
     * `lost` (Mac Not Found).
     */
    fun model(screen: String?, offline: Boolean = false, phoneScreen: String = "phone-demo0000", link: String? = null): AppModel {
        val model = AppModel(store = null, vault = MemoryTokenVault(), services = null)
        val payload = PairingPayload(
            name = "Mac mini", port = 4713, fp = "ab".repeat(32), code = "7K3M-9QZX", lan = listOf("192.168.1.5"), tailnet = listOf("100.101.102.103"),
            bonjour = "AgentSwitch on Mac mini",
        )
        val macs = PairedMacs(servers = listOf(
            ServerProfile(payload = payload, deviceId = "dev-preview"),
            ServerProfile(
                name = "MacBook Pro", port = 4713, fingerprint = "cd".repeat(32), lan = listOf("192.168.1.8"), tailnet = emptyList(),
                bonjour = "AgentSwitch on MacBook Pro", deviceId = "dev-preview-2", pairedAt = System.currentTimeMillis(),
            ),
        ))
        var connection: ConnectionState = ConnectionState.Connected(APIEndpoint(host = "192.168.1.5", port = 4713, kind = EndpointKind.Bonjour))
        var progress = ConnectionProgress().after(connection)
        var report: ConnectionManager.LastReport? = ConnectionManager.LastReport(at = System.currentTimeMillis() - 40_000, reports = DemoData.routeReport)
        // `terminalprofiles`, `newterminalprofile`, `terminalmenuprofile`: Claude Code with more than the Mac's own
        // sign-in (docs/profiles-v0.md §3.3) — a `Profile` row in the new-terminal sheet, `Resume As` in a session's menu.
        val profiles: Map<String, ProfileChoices> = if (screen?.contains("profile") == true) mapOf(
            "claude-code" to ProfileChoices(current = "abc123def0", profiles = listOf(
                ProfileChoice(id = "default", name = "Default", account = "me@example.com"),
                ProfileChoice(id = "abc123def0", name = "work", account = "work@example.com", color = ProfileColor.Violet),
                ProfileChoice(id = "abc123def1", name = "side", color = ProfileColor.Sand),
            // `…profilemany`: the 24 a Mac keeps at most, two of the names alike to near their end (review #4195).
            ) + if (screen.endsWith("many")) (4..22).map { ProfileChoice(id = "p$it", name = "profile $it") } +
                listOf("east", "west").map { ProfileChoice(id = it, name = "client-research-shared-account-$it") } else emptyList()),
        ) else emptyMap()
        // `terminalsconnecting`: the first connection still being made, nothing read yet (the Terminals tab's one line).
        if (screen == "terminalsconnecting") {
            connection = ConnectionState.Selecting
            progress = ConnectionProgress()
        } else if (screen == "terminalsmany") {
            // The long tree (docs/terminal-v0.md §1): one home folder holding everything, as a Mac's real list nests.
            model.terminals.setDemo(TerminalsListProbe.list(0), sessions = TerminalsListProbe.sessions(0), profiles = profiles)
        } else {
            model.terminals.setDemo(DemoData.terminalList(screen), sessions = DemoData.sessions, git = DemoData.git, profiles = profiles)
        }
        if (offline) {
            val start = System.currentTimeMillis() - 150_000
            connection = ConnectionState.Unreachable
            for (i in 0 until 3) progress = progress.after(ConnectionState.Unreachable, at = start + i * 30_000L)
            report = ConnectionManager.LastReport(
                at = System.currentTimeMillis() - 20_000,
                reports = DemoData.routeReport.map { ProbeReport(endpoint = it.endpoint, outcome = ProbeOutcome.Unreachable("请求超时"), seconds = 4.0) },
            )
        }
        // The Files tab's made-up disk (`filesscoped`: as a device given only one folder sees it).
        model.demoFiles = DemoFiles(scope = if (screen == "filesscoped") DemoFiles.scopeFolder else null)
        // The Browser tab's sample tabs (held by this phone as the screen `phoneScreen`, `PhoneScreen.id`).
        model.browser.setDemo(DemoBrowser.list(screen, phoneScreen), DemoBrowser.servers, DemoBrowser.recent, DemoBrowser.zoom(screen),
            browsers = if (screen == "browserprofiles") DemoBrowser.profileBrowsers else null)
        // The Rooms tab's sample rooms: one with its tasks, its shared folder and who is changing which files.
        val roomDetail = when (screen) {
            "roomturnfailed" -> DemoRooms.failedDetail
            "roommembersremote", "roomcardremote" -> DemoRooms.remoteDetail
            "roomcode" -> DemoRooms.codeDetail
            else -> DemoRooms.detail
        }
        val roomList = if (screen == "roomsfencepreview") DemoRooms.fencePreviewList else DemoRooms.list
        val roomAttention = when (screen) {
            "roomsmany" -> DemoRooms.manyAttention
            "roomsfencepreview" -> DemoRooms.fencePreviewAttention
            else -> DemoRooms.attention
        }
        model.rooms.setDemo(roomList, mapOf(DemoRooms.room to roomDetail, DemoRooms.desk to DemoRooms.deskDetail), mapOf(DemoRooms.room to DemoRooms.files), DemoRooms.bytes, roomAttention, DemoRooms.avatars, topics = mapOf(DemoRooms.room to DemoRooms.topics), followed = DemoRooms.followed)
        // What was sent and the Mac has not said back yet (batch2-send.md): `roomsending`, one Sending… and one Not Sent.
        if (screen == "roomsending") {
            val now = System.currentTimeMillis()
            model.rooms.outbox.demo(listOf(
                com.agentswitch.kit.api.RoomOutgoing(cid = "demo0001", room = DemoRooms.room, text = "@web 登录页的按钮颜色按新稿改一下", at = now - 60_000,
                    state = com.agentswitch.kit.api.RoomOutgoing.State.NotSent, why = "图片超过 25 MB，没有发送。", attachments = 1),
                com.agentswitch.kit.api.RoomOutgoing(cid = "demo0002", room = DemoRooms.room, text = "改好了说一声，我在手机上看", at = now - 5_000),
            ))
        }
        var signals = LinkSignals()
        when (link) {
            "nonetwork" -> signals = LinkSignals(offline = true)
            "connecting" -> { connection = ConnectionState.Selecting; progress = progress.after(ConnectionState.Unreachable) }
            "updating" -> signals = LinkSignals(updating = true)
            "lost" -> { connection = ConnectionState.Unreachable; progress = ConnectionProgress(everConnected = true, failures = 40, failingSince = System.currentTimeMillis() - 400_000) }
        }
        model.setDemo(macs, connection, progress, report, signals)
        if (screen == "edgesettings" || screen == "edgeapproval" || screen == "edgelocalapproval") {
            model.edge.setDemo(screen)
        }
        open(model, screen, phoneScreen)
        return model
    }

    /** Where a sample screen's name leads: its tab, and the page opened on it (the iPhone's `AgentSwitchApp`). */
    private fun open(model: AppModel, screen: String?, phoneScreen: String) {
        when {
            screen == null -> Unit
            screen in settingsScreens -> model.tab = MainTab.Settings
            // The Rooms tab (docs/chatroom-v0.md §10); `room…`: the sample room's page, and the sheet its name says (RoomPage).
            screen == "rooms" || screen == "roomsmany" || screen == "roomsfencepreview" -> model.tab = MainTab.Rooms
            screen == "roomdesk" -> { model.tab = MainTab.Rooms; model.openRoomRequest = DemoRooms.desk }
            screen.startsWith("room") -> { model.tab = MainTab.Rooms; model.openRoomRequest = DemoRooms.room }
            // The Dispatch page itself (the app opens on the terminals).
            screen == "home" || screen == "offline" -> model.tab = MainTab.Dispatch
            // The Files tab (docs/files-v0.md §5) on the made-up disk (DemoFiles): its pages in the Files screens.
            screen in filesProjectScreens -> { model.tab = MainTab.Terminals; model.filesShown = true; model.openFilesRequest = DemoFiles.project }
            screen == "fileshome" || screen == "filesscoped" -> { model.tab = MainTab.Terminals; model.filesShown = true; model.openFilesRequest = DemoFiles.home }
            // `Show in Files` for a session whose folder is gone: its nearest level still there (files-v0 §12.4).
            screen == "filesgone" -> { model.tab = MainTab.Terminals; model.filesShown = true; model.openFilesRequest = "${DemoFiles.project}/packages/gone" }
            // The Mac's files in its reply box, as the Files tab hands them over, to a reply begun before (kept as a draft is).
            // A link tapped on a terminal's screen: its page over the terminal, `Done` back to it.
            screen == "linkedpage" -> {
                model.tab = MainTab.Terminals; model.openTerminalRequest = "a1b2c3d4"
                model.linkedPage = DemoBrowser.list(screen, phoneScreen).tabs.firstOrNull { it.id == "vite" }
            }
            screen == "filesreply" -> {
                model.tab = MainTab.Terminals; model.openTerminalRequest = "a1b2c3d4"
                ReplyDrafts.of("a1b2c3d4").box.setTextAndPlaceCursorAtEnd("对照一下 ")
                model.files.handoff = FilesStore.Handoff("a1b2c3d4", listOf(
                    MacPick(path = "${DemoFiles.project}/src/app.ts", isFolder = false),
                    MacPick(path = "${DemoFiles.project}/.env", isFolder = false, sensitive = true),
                ))
            }
            // One terminal's page, in the view its name says.
            screen in terminalPageScreens || screen.startsWith("simple") -> { model.tab = MainTab.Terminals; model.openTerminalRequest = "a1b2c3d4" }
            screen.startsWith("terminal") || screen.startsWith("newterminal") || screen.startsWith("session") -> model.tab = MainTab.Terminals
            screen.startsWith("files") -> { model.tab = MainTab.Terminals; model.filesShown = true }
            screen.startsWith("browser") -> { model.tab = MainTab.Browser; model.openBrowserRequest = DemoBrowser.openRequest(screen) }
        }
    }

    private val filesProjectScreens = setOf(
        "files", "filesopen", "filespreview", "filespreviewlong", "filesimage", "filesselect", "fileschoose", "filessensitive",
        "filesnew", "filesnameerror", "filestrash", "filestrashbusy", "filesselectbar", "filesshare", "filesupload", "filesclash",
    )
    private val settingsScreens = setOf(
        "settings", "mac", "offlinemac", "sessions", "transcript", "transcriptfiles", "clash", "clashmanual", "clashservice",
        "clashrules", "clashcore", "clashcheck", "clashhelp", "clashnodes", "clashtext", "clashsource", "clashsubscription", "clashallnodes", "proxybrowser", "proxyprofile", "profiles", "profile", "keyprofile",
        "passwords", "password", "passwordedit", "about", "licenses", "license",
        // Settings › Rooms on Mac & Rooms & Topics (lead #4153, Batch 1C).
        "roomsettings", "roomsettingsoff", "roomsettingsold", "safeguardrewind", "settingstopics", "macapp", "macappchangelog",
        // Settings › Storage (user #1032): the page, after a clearing, one room's files.
        "storage", "storagecleared", "storageroom",
        // Settings › Appearance › Color Palettes, Customizer & Holiday Themes (#5564).
        "palettelight", "palettedark", "palettecustom", "palettecustomdark", "holidays",
        // Edge Capability Layer Phase 1 & Provider-Sovereign Per-Node Permissions (#6592, #7191).
        "edgesettings", "edgeapproval", "edgelocalapproval",
    )
    private val terminalPageScreens = setOf(
        "terminal", "terminalsealed", "terminalslash", "terminalclose", "terminalkeyboard", "terminalquestion", "terminallink", "terminalpath",
        "filessheet", "filesreply", "linkedpage", "terminalpagerestart", "terminalpagefollow",
    )
}
