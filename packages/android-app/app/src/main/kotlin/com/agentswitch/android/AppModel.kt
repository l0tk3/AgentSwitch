package com.agentswitch.android

import com.agentswitch.kit.api.liveRooms
import com.agentswitch.kit.api.notice
import kotlinx.coroutines.delay
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import com.agentswitch.kit.api.APIError
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.Me
import com.agentswitch.kit.api.OutboxWakes
import com.agentswitch.kit.api.asMacFileSource
import com.agentswitch.kit.feed.Cue
import com.agentswitch.android.platform.Notifier
import com.agentswitch.android.terminals.TerminalsStore
import com.agentswitch.kit.api.PinnedSessionTransport
import com.agentswitch.kit.connection.ConnectionManager
import com.agentswitch.kit.connection.ConnectionLine
import com.agentswitch.kit.connection.ConnectionPhase
import com.agentswitch.kit.connection.LinkSignals
import com.agentswitch.kit.connection.ConnectionProgress
import com.agentswitch.kit.connection.ConnectionState
import com.agentswitch.kit.connection.HTTPEndpointProber
import com.agentswitch.kit.connection.PathMonitoring
import com.agentswitch.kit.connection.ServiceDiscovery
import com.agentswitch.kit.feed.TerminalCueTracker
import com.agentswitch.kit.feed.TerminalDoneTracker
import com.agentswitch.kit.feed.noticeName
import com.agentswitch.kit.feed.noticeWait
import com.agentswitch.kit.feed.spokenWait
import com.agentswitch.kit.pairing.PairedMacs
import com.agentswitch.kit.pairing.PairingPayload
import com.agentswitch.kit.pairing.PairingService
import com.agentswitch.kit.pairing.ServerProfile
import com.agentswitch.kit.storage.LocalStore
import com.agentswitch.kit.storage.TokenVault
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.MainScope
import kotlinx.coroutines.launch
import com.agentswitch.android.platform.Feedback
import com.agentswitch.android.platform.Speaker
import com.agentswitch.kit.feed.LiveSummary

/** The entries side by side (docs/terminal-v0.md §1, browser-v0 §1): terminals first, the app opens on them. */
/** The tabs (docs/chatroom-v0.md §10, 2026-11-22): Files left the bar for a sheet from the Terminals page's top bar; its place is Rooms'. */
enum class MainTab { Terminals, Dispatch, Rooms, Browser, Settings }

/** What the phone itself gives the app: finding the Mac nearby, hearing of network changes, its own name. */
interface PlatformServices {
    fun discovery(): ServiceDiscovery?
    fun paths(): PathMonitoring?
    val deviceName: String

    /** The way to the Mac's LAN address around a VPN on the phone, where there is one (kit `DirectRoute`). */
    fun directRoute(): com.agentswitch.kit.connection.DirectRoute? = null
}

/**
 * App-wide state (the iPhone's `AppModel`): the paired Macs and the current one, the live connection, what was read
 * from it. Views read it as Compose state; everything network-bound goes through `api`, which is pinned to the paired
 * certificate. Everything here is touched on the main thread only.
 */
@Stable
class AppModel(
    private val store: LocalStore?,
    private val vault: TokenVault,
    private val services: PlatformServices?,
    val scope: CoroutineScope = MainScope(),
    /** The cues' sounds and taps; silent by default (sample screens, tests). */
    val feedback: Feedback = Feedback(),
    /** The reading voice; silent by default. */
    val speaker: Speaker = Speaker(),
    /** What the phone keeps (the iPhone's `UserDefaults`): the Files tab's last places, the Browser's addresses and zoom. Null in a preview. */
    val settings: AppSettings? = null,
    /** Where files wait on their way to the Mac or to be shared (the cache directory); null: the JVM's temporary one. */
    tempDir: java.io.File? = null,
    /** Application context for Android Edge single-network & unlocked-keystore storage; null in JVM unit tests. */
    context: android.content.Context? = null,
    /** Root directory for partitioned Edge provider state; null uses in-memory storage. */
    edgeStorageDir: java.io.File? = null,
) {
    /** The app's cache directory: the pages' kept first reads go under it (ResponseCache); null in a preview. */
    private val cacheDir: java.io.File? = tempDir
    /** Every paired Mac; the app talks to the current one only (app-v0 §5 多台 Mac). */
    var macs: PairedMacs by mutableStateOf(PairedMacs())
        private set
    val profile: ServerProfile? get() = macs.current
    var connection: ConnectionState by mutableStateOf(ConnectionState.Idle)
        private set

    /** How the attempts went since the last connection: the tiers of the connection line (control-v0 §5). */
    var connectionProgress: ConnectionProgress by mutableStateOf(ConnectionProgress())
        private set
    var api: AgentSwitchAPI? by mutableStateOf(null)
        private set
    var me: Me? by mutableStateOf(null)
        private set

    /** How each address fared in the last route choice (settings › Mac), for "why can't it connect". */
    var routeReport: ConnectionManager.LastReport? by mutableStateOf(null)
        private set

    /** The app opens on the terminals (2026-10-07, user: 手机默认进入 terminal 页吧): what the phone is used for most. */
    var tab: MainTab by mutableStateOf(MainTab.Terminals)

    /** A pairing link from a tap or a scan, waiting for the user to confirm. */
    var incomingPairingLink: String? by mutableStateOf(null)

    /** Adding a Mac, or pairing again with one that no longer knows this phone: the scanner is asked for. */
    var addingMac: Boolean by mutableStateOf(false)
    var banner: String? by mutableStateOf(null)

    /** Follows the Mac from behind while something is in progress (FollowService); null in sample screens and tests. */
    var follower: com.agentswitch.android.platform.Follower? = null
        set(value) {
            field = value
            edge.attachFollower(value)
        }

    /** The app is in front (its activity is resumed). */
    var inFront: Boolean by mutableStateOf(true)

    /** The app lock is up (RootView): in front, but nothing of it is seen. */
    var locked: Boolean by mutableStateOf(false)

    /**
     * The user sees the app: in front and not locked (review #3007 on the iPhone's). Under the lock what comes is told
     * as from behind — the room or terminal on screen too.
     */
    val looking: Boolean get() = inFront && !locked

    /** The terminals tab (its list, the Mac's other sessions, the colours). */
    val terminals = TerminalsStore()

    /** Edge Capability Layer provider controller (`docs/edge-tools-v0.md`; default Off). */
    val edge = com.agentswitch.android.edge.AndroidEdgeController(context, settings, scope, edgeStorageDir)
    /** The New Terminal sheet's folder, each Mac's its own. */
    private val terminalFolders = settings?.let { com.agentswitch.android.terminals.TerminalFolders(it::string, it::putString) }
    private var terminalCues = TerminalCueTracker()
    private var terminalDone = TerminalDoneTracker()
    private var turnEnds = com.agentswitch.kit.api.TurnEnds()

    /** The phone's own notifications; none in a preview or a test. */
    var notifier: Notifier? = null
        set(value) {
            field = value
            edge.attachNotifier(value)
        }

    /**
     * The terminal whose page is on screen and started (TerminalPage: in front and unlocked): nothing is notified of it
     * while the user sees it, and what was notified of it goes.
     */
    var viewedTerminal: String? = null
        set(value) {
            field = value
            if (value != null) notifier?.clear(value)
        }

    /** A terminal to open on the terminals tab (a notification's link, a demo screen); the tab takes it. */
    var openTerminalRequest: String? by mutableStateOf(null)

    /** A folder to show on the Files tab (a terminal row's `Show in Files`); the tab takes it. */
    var openFilesRequest: String? by mutableStateOf(null)

    /** Files is asked for (the Terminals page's top bar, `Show in Files`): the tabs' root raises its sheet and clears this. */
    var filesShown: Boolean by mutableStateOf(false)

    /** Chat Room's rooms on the Mac shown (docs/chatroom-v0.md). */
    val rooms = com.agentswitch.android.rooms.RoomsStore(scope) { api }

    /** A room being made from an archive, past the tab. */
    val roomImport = com.agentswitch.android.rooms.RoomImport(scope)

    /** The rooms' settings on the Mac shown (Settings › Rooms on Mac; lead #2291, #4153), kept past the page. */
    val roomSettings = com.agentswitch.android.settings.RoomSettingsHolder(scope) { session }

    /** Settings › Storage: the Mac's and this phone's, and a clearing under way, past the page. */
    val storage = com.agentswitch.android.settings.StorageHolder(scope) { session }

    /** Settings › About: GitHub Release self-update check, SHA-256 verified download, and system installer handoff. */
    val appUpdater = com.agentswitch.android.platform.AndroidAppUpdater(
        currentVersion = BuildConfig.VERSION_NAME,
        currentVersionCode = BuildConfig.VERSION_CODE.toLong(),
        expectedPackageName = BuildConfig.APPLICATION_ID,
        scope = scope,
        cacheDir = tempDir,
        context = context,
        settings = settings,
    )

    /** What the user sent and waits goes once the connection says it can (an address again, a network again). */
    private val outboxWakes = OutboxWakes { rooms.outbox.connected() }

    /** A room to open on the Rooms tab (one just made); the tab takes it. */
    var openRoomRequest: String? by mutableStateOf(null)

    /** Where in the room asked for it opens (a 等你处理 notification): the task, the message, a member's card. */
    var openRoomAt: com.agentswitch.android.rooms.RoomOpening? = null

    /** From a 等你处理 notification: the Rooms tab opens the room there. */
    fun openRoom(id: String, at: com.agentswitch.android.rooms.RoomOpening? = null) {
        tab = MainTab.Rooms
        openRoomAt = at
        openRoomRequest = id
    }

    /**
     * 等你处理 read again now and then, from every tab and from behind (FollowService): while the app is not in front,
     * a notification for each thing that newly waits on the user. What waited when the app started is not news.
     */
    suspend fun refreshRoomAttention() {
        val api = api ?: return
        if (!rooms.attentionDue()) return
        val asked = session
        val fresh = rooms.refreshAttention(api)
        if (asked != session || looking) return
        for (item in fresh) notifier?.postRoom(macs.active, item.room, item.identity, item.roomName.ifEmpty { "Rooms" }, item.notice, item.topic, item.seq, item.card, said = item.kind == "question")
    }

    /**
     * A message for the user in a room (iOS LiveFeed's rule, user #782): from each `GET /live`, a room's last message
     * newer than the one seen, for the user — named, answering the user, said in a topic the user follows — and not in
     * the room on screen; what was there at the first read is not news. From every tab and from behind (FollowService).
     * With it the ends of the user's own turns (`TurnEnds`), `Done` or `Incomplete`: only while the user is not looking
     * at the app — it shows them itself (user #2065) — locked counts as not.
     */
    suspend fun refreshLive() {
        val api = api ?: return
        if (rooms.liveUnsupported) return
        val asked = session
        val feed = try { api.liveRooms() } catch (e: kotlinx.coroutines.CancellationException) { throw e } catch (_: Exception) { return }
        if (asked != session) return
        if (feed == null) { rooms.liveUnsupported = true; return }
        val told = synchronized(rooms.said) { rooms.said.receive(feed, watching = if (looking) rooms.watching else null) }
            // Read before the room was cleared: its message is gone.
            .filterNot { com.agentswitch.kit.api.RoomClear.gone(it.last?.seq, rooms.clearedUpTo(it.id)) }
        for (room in told) {
            val last = room.last ?: continue
            notifier?.postRoom(macs.active, room.id, "said:${room.id}", room.name.ifEmpty { "Rooms" }, last.notice(), topic = null, seq = last.seq, card = null, said = true)
        }
        for (end in turnEnds.receive(feed)) {
            if (looking) continue
            val name = terminals.terminals.firstOrNull { it.id == end.id }?.noticeName ?: end.title
            notifier?.post(end.id, "$name · " + (if (end.ok) "Done" else "Incomplete"), if (end.ok) "这一轮结束了" else "这一轮出错了")
        }
    }

    private var manager: ConnectionManager? = null

    /** Bumped whenever the current Mac changes: an answer that arrives later from the one before is dropped. */
    var session = 0
        private set
    private var watcher: Job? = null

    /** What is read again whenever a connection is made or the app comes back: each part of the app adds its own. */
    private val refreshers = ArrayList<suspend () -> Unit>()

    /** What is cleared when the current Mac changes: each part of the app adds its own. */
    private val resetters = ArrayList<() -> Unit>()

    /** The Files tab across its visits (`FilesStore`); joins `onReset`. */
    val files = com.agentswitch.android.files.FilesStore(scope, settings, tempDir ?: java.io.File(System.getProperty("java.io.tmpdir") ?: "."))

    /** The Browser tab's data (`BrowserStore`); joins `onReset`. */
    val browser = com.agentswitch.android.browser.BrowserStore(scope, settings)

    /** The API whose browser routes are those of the browser the tab shows (the shared one, or a profile's own). */
    val browserAPI: AgentSwitchAPI? get() = browser.scoped(api)

    /** A tab to open on the Browser tab (a link's tab, a demo screen; `new`: the new-tab sheet); the tab takes it. */
    var openBrowserRequest: String? by mutableStateOf(null)

    /** A link's page over where the link was (`open(link)`): `Done` goes back there; the screens show it and clear it. */
    var linkedPage: com.agentswitch.kit.api.BrowserTabInfo? by mutableStateOf(null)

    /** The Mac's files to a screen: the API's, or the made-up disk of a sample screen. */
    var demoFiles: com.agentswitch.kit.api.MacFileSource? = null
    val fileSource: com.agentswitch.kit.api.MacFileSource? get() = api?.asMacFileSource() ?: demoFiles

    init {
        rooms.notice = { banner = it }
        rooms.onCleared = { room, upTo -> notifier?.clearRoom(macs.active, room, upTo); com.agentswitch.android.rooms.RoomPictures.forget(room) }
    }
    init { onReset { stoppedUploads(files.reset()); browser.reset(); rooms.reset(); com.agentswitch.android.rooms.RoomPictures.anotherMac(); roomImport.reset(); linkedPage = null; openBrowserRequest = null; openRoomRequest = null; openTerminalRequest = null; openFilesRequest = null; filesShown = false } }

    /** Files that were on their way to the Mac before are not sent to the next one, and it is said (lead #4523). */
    private fun stoppedUploads(n: Int) { com.agentswitch.android.files.FilesStore.stoppedSays(n)?.let { banner = it } }

    val isPaired: Boolean get() = !macs.isEmpty
    val deviceName: String get() = services?.deviceName ?: "Android"

    /** What the connection line says now (user #2488: Waiting for Network · Connecting · Updating · Mac Not Found · Unpaired). */
    val connectionPhase: ConnectionPhase get() = connectionProgress.phase(connection, connectionSignals)

    /** Slow, no network on the phone, nothing answered yet on the address just chosen (the manager's LinkSignals). */
    var connectionSignals: LinkSignals by mutableStateOf(LinkSignals())
        private set

    /** When the line shows the phase: a second after things stopped being well, at once for what needs the user. */
    private var line = ConnectionLine()
    private var lineDue: Job? = null

    /** The connection line is shown (ConnectionLine): gone the moment all is well. */
    var showsConnectionLine: Boolean by mutableStateOf(false)
        private set

    init {
        // The phase as it changes; the grace running out is a change of its own.
        scope.launch {
            snapshotFlow { connectionPhase }.collect { phase ->
                val now = System.currentTimeMillis()
                line = line.after(phase, now)
                showsConnectionLine = line.shows(phase, now)
                lineDue?.cancel()
                lineDue = line.due(phase, now)?.let { wait ->
                    launch {
                        delay(wait)
                        showsConnectionLine = line.shows(connectionPhase, System.currentTimeMillis())
                    }
                }
            }
        }
    }

    /** The pages show what was kept from an earlier run (ResponseCache), from then (ms): said after the state. */
    val keptAt: Long? get() = terminals.keptAt ?: rooms.keptAt

    /** Reads what was saved and connects to the current Mac. Once, when the process starts. */
    fun start() {
        appUpdater.cleanupObsolete()
        try {
            macs = store?.loadMacs() ?: PairedMacs()
            terminalFolders?.adopt(profile?.fingerprint)
        } catch (e: Exception) { banner = e.message }
        connectCurrent()
    }

    fun onRefresh(body: suspend () -> Unit) { refreshers.add(body) }
    /** [body] as the current Mac changes, before anything is asked of the next; the returned function ends it. */
    fun onReset(body: () -> Unit): () -> Unit { resetters.add(body); return { resetters.remove(body) } }

    // MARK: pairing

    fun receivePairingLink(text: String) {
        incomingPairingLink = text
    }

    /**
     * Pairs with the Mac in `payload` and makes it the current one: a Mac paired before is renewed in place, a new one
     * is added. Nothing saved changes unless the pairing succeeded.
     */
    suspend fun pair(payload: PairingPayload, deviceName: String) {
        val transport = PinnedSessionTransport(payload.fp, services?.directRoute())
        val outcome = PairingService(transport, services?.discovery()).pair(payload, deviceName)
        vault.save(outcome.token, outcome.profile.tokenAccount)
        stopConnection()
        resetSession()
        save(macs.adding(outcome.profile))
        connect(outcome.token, transport)
    }

    /** Talk to another paired Mac: what came from the current one goes. */
    fun switchTo(fingerprint: String) {
        if (fingerprint == profile?.fingerprint || macs.server(fingerprint) == null) return
        stopConnection()
        resetSession()
        save(macs.activating(fingerprint))
        connectCurrent()
    }

    /**
     * Removes the current Mac (its token, its details and everything fetched from it) and moves to the next one, or
     * back to pairing when none is left.
     */
    fun forget() {
        val old = profile ?: return
        stopConnection()
        resetSession()
        try { vault.delete(old.tokenAccount) } catch (_: Exception) { /* nothing was kept */ }
        cacheDir?.let { com.agentswitch.kit.storage.ResponseCache.forMac(it, old.fingerprint).clear() }
        terminalFolders?.forget(old.fingerprint)
        rooms.replyDrafts.forget(old.fingerprint)
        edge.forgetNode(old.fingerprint)
        save(macs.removing(old.fingerprint))
        connectCurrent()
    }

    /** The Mac no longer knows this phone: scan its QR code again (pairing renews it in place). */
    fun pairAgain() {
        addingMac = true
    }

    /**
     * `body` asked of another paired Mac, without switching to it (a room moved there, user #328): its own token and
     * pinned certificate, its address found once, the connection let go after. Throws what the Mac or the way to it said.
     */
    suspend fun <T> onMac(fingerprint: String, body: suspend (AgentSwitchAPI) -> T): T {
        val other = macs.server(fingerprint) ?: throw APIError.Unreachable
        val token = try { vault.load(other.tokenAccount) } catch (_: Exception) { null } ?: throw APIError.Unauthorized
        val transport = PinnedSessionTransport(other.fingerprint, services?.directRoute())
        val manager = ConnectionManager(book = other, token = token, discovery = services?.discovery(), prober = HTTPEndpointProber(transport))
        try {
            return body(AgentSwitchAPI(endpoints = manager, transport = transport, token = token))
        } finally {
            manager.stop()
        }
    }

    /** `body`'s answer, or null when the current Mac changed while waiting for it (or it failed: `handle` then). */
    suspend fun <T> fetch(quiet: Boolean = false, body: suspend (AgentSwitchAPI) -> T): T? {
        val api = api ?: return null
        val asked = session
        return try {
            val value = body(api)
            if (asked == session) value else null
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            if (asked == session && !quiet) handle(e, api)
            null
        }
    }

    private fun save(next: PairedMacs) {
        macs = next
        try { store?.saveMacs(next) } catch (e: Exception) { banner = e.message }
    }

    /** Clears what was fetched from the current Mac, before switching or removing it. */
    private fun resetSession() {
        session += 1
        // What was said of the last one, or of a link that would not pair, is over (review #4248); what saving the next
        // one says comes after.
        banner = null
        connection = ConnectionState.Idle
        connectionProgress = ConnectionProgress()
        connectionSignals = LinkSignals()
        outboxWakes.reset()
        routeReport = null
        api = null
        me = null
        // Immediately invalidate Edge streams, remote approval cards, and queued callbacks on Mac switch/re-pair (#7288).
        edge.syncRuntime(
            api = null,
            profile = null,
            connected = false,
            inFront = inFront,
            locked = locked,
            pairedPorts = macs.servers.mapTo(LinkedHashSet()) { it.port },
        )
        terminalCues = TerminalCueTracker()
        terminalDone = TerminalDoneTracker()
        turnEnds = com.agentswitch.kit.api.TurnEnds()
        terminals.reset()
        for (reset in resetters) reset()
        syncLive()
    }

    // MARK: connection

    /** Connects to the current Mac with its saved token; without one it is shown as no longer paired. */
    private fun connectCurrent() {
        val current = profile ?: return
        val token = try { vault.load(current.tokenAccount) } catch (_: Exception) { null }
        if (token == null) {
            connection = ConnectionState.Unauthorized
            return
        }
        connect(token, PinnedSessionTransport(current.fingerprint, services?.directRoute()))
    }

    private fun connect(token: String, transport: PinnedSessionTransport) {
        val profile = profile ?: return
        stopConnection()
        val manager = ConnectionManager(book = profile, token = token, discovery = services?.discovery(), prober = HTTPEndpointProber(transport))
        // Whether there is a network at all is known before a page can read (review #2557): nothing goes out on none.
        services?.paths()?.let { manager.startMonitoring(it) }
        this.manager = manager
        api = AgentSwitchAPI(endpoints = manager, transport = transport, token = token).also {
            // The pages' first reads kept for the next start and for no network; the same read asked twice shares one.
            it.cache = cacheDir?.let { dir -> com.agentswitch.kit.storage.ResponseCache.forMac(dir, profile.fingerprint) }
            it.coalescer = com.agentswitch.kit.storage.ReadCoalescer()
        }
        connectionSignals = LinkSignals()
        outboxWakes.reset()
        if (!inFront) manager.leave()
        watcher = scope.launch {
            launch { manager.states().collect { connectionChanged(manager, it) } }
            launch { manager.signals().collect { if (manager === this@AppModel.manager) signalsChanged(it) } }
            manager.reselect()
        }
    }

    private fun stopConnection() {
        watcher?.cancel()
        watcher = null
        manager?.stop()
        manager = null
    }

    private fun signalsChanged(signals: LinkSignals) {
        // A network again: what failed without one says nothing of the Mac (Mac Not Found's six minutes start over).
        if (connectionSignals.offline && !signals.offline) connectionProgress = connectionProgress.online()
        connectionSignals = signals
        // The same Wi-Fi back keeps the address: only here is it said that what waits can go (review #2689).
        outboxWakes.signals(signals)
    }

    private fun connectionChanged(from: ConnectionManager, state: ConnectionState) {
        if (from !== manager) return
        val wasConnected = connection.endpoint != null
        connection = state
        connectionProgress = connectionProgress.after(state)
        if (state != ConnectionState.Selecting) routeReport = from.lastReport
        // What the user sent while there was none (or another) goes now, in order (batch2-ios.md §4).
        outboxWakes.state(state)
        if (state.endpoint != null && !wasConnected) {
            scope.launch {
                refreshAll()
                refreshAddresses()
                fetch(quiet = true) { it.me() }?.let { me = it }
            }
        }
    }

    /**
     * Back in the foreground (control-v0 §5): the address in use is checked at once, since it may have gone while the
     * phone slept (another Wi-Fi, Tailscale off), and a new one chosen if it does not answer; then a refresh. A
     * connection that comes back refreshes by itself (connectionChanged).
     */
    fun resume() {
        rooms.outbox.front()
        val manager = manager ?: return
        if (connection == ConnectionState.Unauthorized) return
        val before = connection.endpoint
        val asked = ++resumes
        scope.launch {
            // Behind again before this began (review #2600): no check at all, it would send a /healthz off the screen.
            if (asked != resumes || !inFront || manager !== this@AppModel.manager) return@launch
            val state = manager.verify()
            // Behind again, or back once more since (review #2587): that check's refresh is not this one's.
            if (asked != resumes || !inFront || manager !== this@AppModel.manager) return@launch
            val endpoint = state.endpoint
            // The address checked: what the user sent and waits goes now (batch2-ios.md §4).
            if (endpoint != null) rooms.outbox.connected()
            if (endpoint != null && endpoint == before) {
                refreshAll()
                refreshAddresses()
            }
        }
    }

    /** Counts the times the app came to the front: a check's refresh is made only for the last. */
    private var resumes = 0

    /** Off the screen: the connection makes no retries of its own (Follow in Background's reads look for the Mac themselves). */
    fun stopped() {
        resumes += 1
        manager?.leave()
        // Behind, what waits is not sent again on a timer (batch2-ios.md §4); one on its way goes on.
        rooms.outbox.leave()
    }

    fun reconnect() {
        val manager = manager ?: return
        scope.launch { manager.reselect() }
    }

    // MARK: data

    suspend fun refreshAll() {
        for (refresh in refreshers.toList()) refresh()
    }

    /** From a notification: the terminals tab opens the terminal. */
    fun openTerminal(id: String) {
        tab = MainTab.Terminals
        openTerminalRequest = id
    }

    /** A folder in Files (a terminal row's `Show in Files`): the sheet rises over the Terminals page. */
    fun showInFiles(path: String) {
        openFilesRequest = path
        tab = MainTab.Terminals
        filesShown = true
    }

    /**
     * The terminals' list, from any tab (terminal-v0 §1): the tab's badge, and a notification for a terminal that
     * newly waits and for one whose turn ended — not for the one on screen in front. `sessions`: the Mac's other
     * sessions too (the tab's own refresh).
     */
    suspend fun refreshTerminals(sessions: Boolean = false) {
        val api = api ?: return
        val asked = session
        terminals.refresh(api, sessions)
        if (asked != session) return
        val fresh = terminalCues.newlyWaiting(terminals.terminals)
        // The "needs you" cue for a terminal that newly waits, read aloud in voice mode.
        if (fresh.isNotEmpty()) {
            feedback.play(Cue.NeedsYou, speaking = speaker.isSpeaking)
            if (feedback.voiceMode) {
                speaker.say(fresh.joinToString("。") { it.spokenWait }, key = "terminals:" + fresh.joinToString(",") { it.id })
            }
        }
        val seen = if (looking) viewedTerminal else null
        for (terminal in fresh) if (terminal.id != seen) notifier?.post(terminal.id, "${terminal.noticeName} · Needs You", terminal.noticeWait)
        // A turn's end is told from `/live`'s ends, which say how it went — asked at once, before the following ends
        // with the last terminal's rest or exit (`syncLive`). Without `/live`, from a working terminal gone idle, with no sound.
        val done = terminalDone.newlyDone(terminals.terminals)
        turnEnds.look(terminals.terminals, System.currentTimeMillis())
        if (!rooms.liveUnsupported && turnEnds.waits(System.currentTimeMillis())) refreshLive()
        if (asked != session) return
        if (rooms.liveUnsupported && !looking) for (terminal in done) notifier?.post(terminal.id, "${terminal.noticeName} · Done", "这一轮结束了", ring = false)
        // Each asking lets a wait that is over run out (FollowRule).
        syncLive()
    }

    /**
     * What is in progress — the terminals at work or waiting (assistant-v0 §4) — goes to the ongoing notification, and
     * while there is any the Mac is followed from behind (FollowService). The iPhone feeds its Live Activity from the
     * same summary.
     */
    fun syncLive() {
        follower?.sync(LiveSummary.state(terminals.terminals), profile?.name ?: "Mac", ending = !rooms.liveUnsupported && turnEnds.waits(System.currentTimeMillis()))
    }

    /**
     * The app leaves the screen (FollowService): what the terminals are doing is asked once more now and once a moment
     * later, so that a reply sent just before leaving — its terminal not yet said to be at work — still starts the
     * following. Android lets a service start for a few seconds after an app left the screen, not later.
     */
    fun leaving() {
        if (follower?.enabled != true || api == null) return
        scope.launch {
            refreshTerminals()
            delay(leavingRecheckMs)
            if (!inFront) refreshTerminals()
        }
    }

    /**
     * The Mac's current addresses into the saved profile and the address choice, so a phone paired while Tailscale was
     * off (or before the Mac's LAN address changed) still finds it elsewhere next time. Asked when a connection is
     * made, when the app comes back to the front, and every `addressRefreshInterval` while connected.
     */
    suspend fun refreshAddresses() {
        val api = api ?: return
        val profile = profile ?: return
        val now = try { api.addresses() } catch (e: CancellationException) { throw e } catch (_: Exception) { return }
        val updated = profile.updated(now) ?: return
        if (updated.fingerprint != this.profile?.fingerprint) return
        save(macs.updating(updated))
        manager?.update(updated)
    }

    /**
     * Central error funnel: a 401 anywhere means this phone is no longer paired. A network failure is left to the
     * connection line (无法连接（第 N 次）…), which says it better and goes away by itself once the Mac is back.
     * [asked] is the Mac the call went to: what an earlier one still answers after a switch (that this phone is not
     * paired with it, say) is not said of the one that is connected now.
     */
    fun handle(error: Throwable, asked: AgentSwitchAPI?) = errors.handle(error, asked)

    /** [asked] is still the Mac connected (null: none is): see [MacErrors.isCurrent]. */
    fun isCurrent(asked: AgentSwitchAPI?): Boolean = errors.isCurrent(asked)

    private val errors = MacErrors({ api }, { connection = ConnectionState.Unauthorized; banner = it }, { banner = it })

    /**
     * The sample screens (a debug build's `uiDemo`): a paired Mac and a connection that were never made, no network.
     * Nothing is saved (the store and the vault of such a model are in memory).
     */
    fun setDemo(macs: PairedMacs, connection: ConnectionState, progress: ConnectionProgress, routeReport: ConnectionManager.LastReport? = null, signals: LinkSignals = LinkSignals()) {
        this.macs = macs
        this.connection = connection
        this.connectionProgress = progress
        this.routeReport = routeReport
        this.connectionSignals = signals
    }

    companion object {
        /** How long after leaving the screen the terminals are asked about a second time (leaving). */
        const val leavingRecheckMs = 2_500L
        /** While connected the Mac is asked for its addresses again this often (app-v0 §5). */
        const val addressRefreshIntervalMs = 300_000L
    }
}
