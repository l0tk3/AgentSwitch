package com.agentswitch.android.terminals

import androidx.compose.ui.text.withStyle
import android.Manifest
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.net.Uri
import android.webkit.MimeTypeMap
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.statusBars
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.RectangleShape
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.layout.IntrinsicMeasurable
import androidx.compose.ui.layout.IntrinsicMeasureScope
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.layout.Measurable
import androidx.compose.ui.layout.MeasureResult
import androidx.compose.ui.layout.MeasureScope
import androidx.compose.ui.layout.MultiContentMeasurePolicy
import androidx.compose.ui.layout.boundsInRoot
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.platform.LocalView
import androidx.core.view.WindowCompat
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.foundation.text.input.TextFieldState
import com.agentswitch.android.design.asksWholeWidth
import com.agentswitch.android.design.become
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntRect
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.constrainHeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.Popup
import androidx.compose.ui.window.PopupPositionProvider
import androidx.compose.ui.window.PopupProperties
import androidx.lifecycle.compose.LifecycleStartEffect
import com.agentswitch.android.LocalAppModel
import com.agentswitch.android.LocalNav
import com.agentswitch.android.files.MacFilesSheet
import com.agentswitch.kit.api.MacPick
import com.agentswitch.android.LocalSettings
import com.agentswitch.android.design.AgentSwitchTheme
import com.agentswitch.android.design.BarBack
import com.agentswitch.android.design.BrailleSpinner
import com.agentswitch.android.design.ChristmasBarBackdrop
import com.agentswitch.android.design.ChristmasFairyLightsBar
import com.agentswitch.android.design.ClassicWaitingDot
import com.agentswitch.android.design.DitherShadow
import com.agentswitch.android.design.HairRule
import com.agentswitch.android.design.LocalLook
import com.agentswitch.android.design.LocalPalette
import com.agentswitch.android.design.Palette
import com.agentswitch.android.design.PixelBox
import com.agentswitch.android.design.PixelBoxEffect
import com.agentswitch.kit.api.RestartWords
import com.agentswitch.kit.api.successor
import com.agentswitch.android.design.PixelIconView
import com.agentswitch.android.design.PixelSprite
import com.agentswitch.android.design.PlainField
import com.agentswitch.android.design.SquareButton
import com.agentswitch.android.design.SquareIconButton
import com.agentswitch.android.design.Theme
import com.agentswitch.android.design.framed
import com.agentswitch.android.design.glitch
import com.agentswitch.android.design.grounded
import com.agentswitch.android.design.lookWord
import com.agentswitch.android.design.mono
import com.agentswitch.android.design.plain
import com.agentswitch.android.design.screenRefresh
import com.agentswitch.android.design.waitingBlink
import com.agentswitch.android.demo.DemoData
import com.agentswitch.android.demo.LocalDemo
import com.agentswitch.android.demo.LocalDemoScreen
import com.agentswitch.android.platform.ImagePrep
import com.agentswitch.android.platform.PhoneScreen
import com.agentswitch.kit.api.SubagentDisplay
import com.agentswitch.kit.api.SubagentSheetScope
import com.agentswitch.kit.api.SubagentSummary
import com.agentswitch.kit.api.TerminalDaybreak
import com.agentswitch.kit.api.TerminalInfo
import com.agentswitch.kit.api.TerminalKey
import com.agentswitch.kit.api.TerminalModelMenu
import com.agentswitch.kit.api.TerminalModelOption
import com.agentswitch.kit.api.TerminalStatus
import com.agentswitch.kit.api.TerminalSubagent
import com.agentswitch.kit.api.sessionSubagents
import kotlinx.coroutines.CancellationException
import com.agentswitch.kit.design.PixelArt
import com.agentswitch.kit.design.PixelIcon
import com.agentswitch.kit.feed.EffortDisplay
import com.agentswitch.kit.feed.LinkAction
import com.agentswitch.kit.feed.RecordDisplay
import com.agentswitch.kit.feed.ScreenLink
import com.agentswitch.kit.feed.SlashCommand
import com.agentswitch.kit.feed.TappedLink
import com.agentswitch.kit.feed.TerminalDraft
import com.agentswitch.kit.feed.TerminalTree
import com.agentswitch.kit.files.GivenPictures
import com.agentswitch.kit.files.PastedWords
import com.agentswitch.kit.files.UploadFile
import com.agentswitch.kit.live.ShadedSprite
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlin.math.abs
import kotlin.math.roundToInt

/**
 * One terminal on the phone (docs/terminal-v0.md §1; the iPhone's `TerminalPage`): the live screen (drag to scroll —
 * the wheel notches sent show at its right; pinch for the text size; tap to put the keyboard away; a tap on a link — an
 * address, a path of the Mac's — opens it, a long press on one offers its menu), drawn in top down with a scanline as
 * it comes, permission requests as cards over its top, the key bar and the reply box under it. A reply goes as typed
 * or, from the lock, through the Mac's sealer in the sealed box; `/` lists the agent's commands; keys go by name. The
 * menu renames or closes it (asked first; the record may go too). What needs you — a permission, the exit, an error —
 * glitches once; the questions are pixel boxes. The other view of the same session is its record (the simple view,
 * docs/simple-view-v0.md): its body is another file's (`TerminalRecordView`), the page around it is this one.
 *
 * `terminal` is the terminal as the list had it when the page was opened.
 *
 * What differs from the iPhone: the keyboard resizes the page (`imePadding`), the system pickers bring the `+` menu's
 * camera (a preview-sized picture: no file provider is declared), photos and files; `Files on Mac` waits for the Files
 * tab's own sheet (a path on the screen, and `Show in Files`, go to the Files tab instead); a web link opens in the
 * phone's browser, a Mac file's link in the Files tab; no haptics.
 */
@Composable
fun TerminalPage(terminal: TerminalInfo, from: String = "Terminals") {
    val settings = LocalSettings.current
    val look = LocalLook.current
    val demo = LocalDemo.current
    val demoScreen = if (demo) LocalDemoScreen.current else null
    val scope = rememberCoroutineScope()
    val id = terminal.id
    var viewMode by remember(id) { mutableStateOf(TerminalViewMode.saved(settings, id, demoScreen)) }
    val page = remember(id) {
        val size = settings.float("terminal.fontSize", 10f)
        if (demo) TerminalPageModel.demo(terminal, DemoData.terminalScreen(demoScreen), DemoData.slashCommands, scope, size, showsScreen = viewMode == TerminalViewMode.Terminal).also {
            if (demoScreen == "simpleerrors") it.error = "Attachment skipped: screenshot-4k.png exceeds 25 MB limit"
        }
        else TerminalPageModel(terminal, size, viewMode == TerminalViewMode.Terminal, PhoneScreen.id(settings), scope)
    }
    val record = remember(id) { SessionRecordModel(demo = if (demo) { h, sid -> DemoData.sessionRecord(h, sid, demoScreen) } else null) }
    // The page of a terminal is dark in light mode too (docs/ui-v0.md §3b): raw terminal stays dark & ANSI untouched,
    // while Simple View follows the app's active theme (including Light/Dark and active holiday).
    val appDark = Theme.isDark
    val appHoliday = Theme.holiday
    val appPalette = LocalPalette.current
    // The bars of the phone read light on the terminal's dark ground in light mode too.
    val view = LocalView.current
    val darkPage = viewMode == TerminalViewMode.Terminal
    DisposableEffect(darkPage, appDark) {
        val window = (view.context as? android.app.Activity)?.window
        val controller = window?.let { WindowCompat.getInsetsController(it, view) }
        if (darkPage && controller != null) DarkBars.hold(controller)
        onDispose { if (darkPage && controller != null) DarkBars.release(controller) }
    }
    AgentSwitchTheme(
        look,
        dark = if (viewMode == TerminalViewMode.Simple) appDark else true,
        holiday = if (viewMode == TerminalViewMode.Simple) appHoliday else com.agentswitch.kit.design.HolidayTheme.None,
        palette = if (viewMode == TerminalViewMode.Simple) appPalette else Palette.of(look, dark = true, christmas = false),
    ) {
        PageContent(terminal, from, page, record, viewMode) { mode ->
            viewMode = mode
            mode.save(settings, id)
            page.show(mode == TerminalViewMode.Terminal)
        }
    }
}

/** A menu to show by its anchor (`PixelBox` as a menu). */
private class PageMenu(val head: String?, val anchor: Rect, val width: Dp = PixelBox.menuWidth, val actions: List<PixelBox.Action>)

/** A held link's menu: the link and where it is (window pixels). */
private class LinkMenu(val hit: ScreenLink, val anchor: Rect)

/** Said over the screen for a moment (`Link Copied`): each saying is its own, even the same words again. */
private class Said(val words: String)

private val keys: List<Pair<TerminalKey, String>> = listOf(
    TerminalKey.Enter to "⏎", TerminalKey.Backspace to "⌫", TerminalKey.Up to "↑", TerminalKey.Down to "↓", TerminalKey.One to "1",
    TerminalKey.Two to "2", TerminalKey.Three to "3", TerminalKey.Y to "y", TerminalKey.N to "n", TerminalKey.Esc to "esc",
    TerminalKey.Tab to "tab", TerminalKey.ShiftTab to "⇧tab", TerminalKey.Left to "←", TerminalKey.Right to "→",
    TerminalKey.PageUp to "pgup", TerminalKey.PageDown to "pgdn", TerminalKey.CtrlC to "^C",
)

@Composable
private fun PageContent(opened: TerminalInfo, from: String, page: TerminalPageModel, record: SessionRecordModel, mode: TerminalViewMode, setMode: (TerminalViewMode) -> Unit) {
    val model = LocalAppModel.current
    val settings = LocalSettings.current
    val nav = LocalNav.current
    val look = LocalLook.current
    val context = LocalContext.current
    val demoScreen = if (LocalDemo.current) LocalDemoScreen.current else null
    val scope = rememberCoroutineScope()
    val focusManager = LocalFocusManager.current
    val keyboard = LocalSoftwareKeyboardController.current
    val classic = look.isClassic
    val id = opened.id
    val simple = mode == TerminalViewMode.Simple

    // The reply's field (lead #3144: a field over a state, so the keyboard offers it pictures): the terminal's reply,
    // the same on every page of it and kept while they are closed (lead #3314).
    val reply = page.reply.box
    var replying by remember { mutableStateOf(false) }
    var sealing by remember { mutableStateOf(false) }
    var showKeys by remember { mutableStateOf(false) }
    var verbose by remember { mutableStateOf(settings.bool("record.verbose", false)) }
    val textStep = remember { readStep(settings) }
    var menu by remember { mutableStateOf<PageMenu?>(null) }
    var renaming by remember { mutableStateOf(false) }
    var confirmClose by remember { mutableStateOf(false) }
    var linkMenu by remember { mutableStateOf<LinkMenu?>(null) }
    var said by remember { mutableStateOf<Said?>(null) }
    var wheeled by remember { mutableIntStateOf(0) }
    var wheelStamp by remember { mutableIntStateOf(0) }
    var screenOrigin by remember { mutableStateOf(Offset.Zero) }
    val focus = remember { FocusRequester() }
    val demo = LocalDemo.current
    var fetchedSubagents by remember(opened.harness, id) { mutableStateOf<List<SubagentSummary>>(emptyList()) }
    var openSubagent by remember(id) { mutableStateOf<SubagentOpenRequest?>(null) }

    val listed = model.terminals.terminals.firstOrNull { it.id == page.id } ?: opened
    val workdir = listed.workdir
    val restarts = remember(id) { TerminalRestarts(model) }
    val restartMark = if (page.status == TerminalStatus.Exited) null else RestartWords.mark(listed, page.id in model.terminals.restarting)
    val recordSession = page.recordSession ?: listed.agentSessionId
    val prompting = page.status == TerminalStatus.Waiting && page.permissions.isEmpty()
    val canDeleteRecord = page.ownsRecord && page.harness == "claude-code"
    val status = if (page.permissions.isEmpty()) page.status else TerminalStatus.Waiting

    // MARK: what the page watches

    DisposableEffect(page) {
        model.notifier?.prepare()
        onDispose { page.stop() }
    }
    // Seen (in front, not locked: the page's lifecycle, platform/AppLock.kt `UnderTheLock`): the stream and the size are
    // this phone's, and nothing is notified of it. Behind or locked the stream ends and the size goes back to the Mac;
    // opened under the lock (a notification), it does not start until it is seen (review #3008 on the iPhone's).
    var started by remember(page) { mutableStateOf(false) }
    LifecycleStartEffect(page) {
        if (started) page.resume() else { started = true; page.start(model.api, model.terminals.style) }
        model.viewedTerminal = page.id
        onStopOrDispose {
            page.suspend()
            if (model.viewedTerminal == page.id) model.viewedTerminal = null
        }
    }
    // The Mac's colours, when they arrive after the page.
    LaunchedEffect(model.terminals.style) { model.terminals.style?.let { page.screen.apply(it) } }
    // The title's git: the list (read from every tab) follows a `cd`; the folders' git is otherwise read only on the terminals tab.
    LaunchedEffect(Unit) {
        while (true) {
            model.terminals.refreshGit(model.api)
            delay(10_000)
        }
    }
    val liveSubagents = if (page.activityKnown) page.subagents else listed.subagents
    val mergedSubagents = remember(fetchedSubagents, liveSubagents) { SubagentDisplay.mergeLive(fetchedSubagents, liveSubagents) }
    val runningSubagents = remember(mergedSubagents) { SubagentDisplay.runningOf(mergedSubagents) }

    suspend fun refreshSubagents() {
        val sid = recordSession
        if (demo) {
            fetchedSubagents = DemoData.subagents(demoScreen)
            return
        }
        val api = model.api ?: return
        if (sid == null) {
            fetchedSubagents = emptyList()
            return
        }
        try {
            fetchedSubagents = api.sessionSubagents(listed.harness, sid)
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
        }
    }

    // The record of the terminal's session: read when the page opens in the simple view and when the agent says which
    // session it is; again whenever the Mac says it changed, and on a timer besides (OpenCode's sessions share one
    // database, and an older Mac says nothing).
    LaunchedEffect(listed.harness, recordSession, simple) {
        if (!simple) return@LaunchedEffect
        record.follow(listed.harness, recordSession)
        record.refresh(model.api)
        refreshSubagents()
        while (true) {
            delay(
                when {
                    runningSubagents.isNotEmpty() -> 3_000L
                    page.recordRev == null -> if (page.status == TerminalStatus.Working) 3_000L else 10_000L
                    else -> 20_000L
                },
            )
            record.refresh(model.api)
            refreshSubagents()
        }
    }
    LaunchedEffect(page.recordRev) {
        if (simple && page.recordRev != null) {
            record.refresh(model.api)
            refreshSubagents()
        }
    }
    LaunchedEffect(page.status, liveSubagents.size) {
        if (simple) {
            record.refresh(model.api)
            refreshSubagents()
        }
    }
    // Restarted on its agent's new version (lead #4183): the new terminal takes this page's place, while the page is
    // still here (left, it is not brought back).
    val navKey = "terminal/${page.id}"
    val inList = model.terminals.terminals.firstOrNull { it.id == page.id }
    // As last listed: gone from the list, `listed` is as it was opened.
    var lastListed by remember(id) { mutableStateOf(opened) }
    LaunchedEffect(inList) { if (inList != null) lastListed = inList }
    fun goOn(next: String) {
        if (!nav.shows(navKey)) return
        nav.close(navKey)
        model.openTerminal(next)
    }
    val restartedAs = model.terminals.restarted[page.id]
    LaunchedEffect(restartedAs) { restartedAs?.let { goOn(it) } }
    LaunchedEffect(page.removed) {
        if (page.removed) {
            val was = lastListed
            // The reply kept for it went with the model's `end` (review #3284).
            TerminalViewMode.forget(settings, page.id)
            model.terminals.remove(page.id)
            // Restarting: where it goes on comes with the Mac's answer (`restartedAs`).
            snapshotFlow { page.id in model.terminals.restarting }.first { !it }
            model.terminals.restarted[page.id]?.let { goOn(it) }
            // The Mac restarted it once it rested, or it was asked for elsewhere.
            if (nav.shows(navKey) && (was.restartPending || was.outdated)) {
                model.refreshTerminals()
                model.terminals.terminals.successor(was)?.let { goOn(it.id) }
            }
            nav.close(navKey)
        }
    }
    // The reply box is for this phone: the size is its own.
    LaunchedEffect(replying) { if (replying) page.userActed() }
    // A placeholder deleted from the box takes its file out.
    LaunchedEffect(reply) {
        snapshotFlow { reply.text.toString() }.collect { text -> page.keepDraftFiles(text) }
    }
    LaunchedEffect(said) {
        if (said == null) return@LaunchedEffect
        delay(1400)
        said = null
    }
    LaunchedEffect(wheelStamp) {
        if (wheelStamp == 0) return@LaunchedEffect
        delay(700)
        wheeled = 0
    }

    fun say(words: String) { said = Said(words) }
    fun focusReply() { focus.requestFocus(); keyboard?.show() }
    fun hideKeyboard() { focusManager.clearFocus(); keyboard?.hide() }
    fun show(next: TerminalViewMode) {
        if (next == mode) return
        hideKeyboard()
        setMode(next)
    }

    // MARK: files in the reply

    /**
     * While a reply is on its way the box takes no picture or file, from the keyboard, a long press or `+` (lead #3182):
     * said for a moment (an error line would be cleared by the reply's answer), and true.
     */
    fun refused(): Boolean {
        val why = page.refusal() ?: return false
        say(why)
        return true
    }

    /**
     * Picked files: kept for the reply, their placeholders put where the caret is now; nothing is sent yet. How many
     * went in; null when none is taken now, and the page has said why.
     */
    fun addFiles(files: List<UploadFile>): Int? {
        if (refused()) return null
        val tokens = page.addDraftFiles(files)
        if (tokens.isEmpty()) return 0
        reply.putTokens(tokens, replying)
        focusReply()
        return tokens.size
    }

    /**
     * Files being read for the reply: counted from now, before any reading, until `work` ends, however it ends; while a
     * reply is on its way not read, and said (`TerminalPageModel.whileReading`).
     */
    fun whileReading(work: suspend () -> Unit) {
        scope.launch(start = CoroutineStart.UNDISPATCHED) { page.whileReading(work)?.let { say(it) } }
    }

    val takePicture = rememberLauncherForActivityResult(ActivityResultContracts.TakePicturePreview()) { bitmap: Bitmap? ->
        if (bitmap == null) return@rememberLauncherForActivityResult
        val out = java.io.ByteArrayOutputStream()
        if (bitmap.compress(Bitmap.CompressFormat.JPEG, 92, out)) addFiles(listOf(UploadFile("photo.jpg", "image/jpeg", out.toByteArray())))
    }
    val askCamera = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        if (granted) takePicture.launch(null) else page.error = "没有相机权限，无法拍照。"
    }
    val pickPhotos = rememberLauncherForActivityResult(ActivityResultContracts.PickMultipleVisualMedia(5)) { uris ->
        if (uris.isEmpty()) return@rememberLauncherForActivityResult
        whileReading {
            val files = withContext(Dispatchers.IO) {
                uris.mapIndexedNotNull { i, uri -> readPicture(context, uri, "photo-${i + 1}") }
            }
            if (files.isNotEmpty()) addFiles(files)
        }
    }
    val pickFiles = rememberLauncherForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { uris ->
        if (uris.isEmpty()) return@rememberLauncherForActivityResult
        whileReading {
            val (files, skipped) = withContext(Dispatchers.IO) { readFiles(context, uris) }
            if (skipped.isNotEmpty()) page.error = "未发送：${skipped.joinToString("、")}（超过 50 MB 或无法读取）"
            if (files.isNotEmpty()) addFiles(files)
        }
    }

    /** Files of the Mac's, from the Files tab or its sheet: placeholders in the reply, their paths go to the agent. */
    fun takeMacFiles(picks: List<MacPick>) {
        if (refused()) return
        val tokens = page.addMacFiles(picks)
        if (tokens.isEmpty()) return
        reply.putTokens(tokens, replying)
        focusReply()
    }

    /** `+` › Files on Mac / `Show in Files` / file links: the Files browser as an in-page sheet over the terminal. */
    fun presentMacFiles(start: String? = workdir, file: String? = null) {
        nav.present("filessheet") {
            MacFilesSheet(terminal = id, start = start, file = file, onPick = { picks -> nav.dismiss("filessheet"); takeMacFiles(picks) }, onClose = { nav.dismiss("filessheet") })
        }
    }

    // What did not come is counted by what is in the box in the end, not by what was read (review #3255).
    fun pasteImages() = whileReading {
        val pasted = pastedImages(context)
        val added = if (pasted.files.isEmpty()) 0 else addFiles(pasted.files) ?: return@whileReading
        PastedWords.clipboard(added, pasted.unreadable + pasted.files.size - added)?.let { page.error = it }
    }

    /** Pictures the keyboard offered (ReplyBox), read off the main thread; their placeholders where the caret is then. */
    fun takeOffered(uris: List<Uri>) = whileReading {
        val read = withContext(Dispatchers.IO) { givenPictures(context, uris, othersUnreadable = true) { i -> if (uris.size == 1) "pasted" else "pasted-${i + 1}" } }
        val added = if (read.files.isEmpty()) 0 else addFiles(read.files) ?: return@whileReading
        PastedWords.given(unreadable = uris.size - added)?.let { page.error = it }
    }

    fun capture() {
        if (context.checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) takePicture.launch(null)
        else askCamera.launch(Manifest.permission.CAMERA)
    }

    // MARK: sending

    // Looked at again when Send is tapped, not as the page last drew: a picture given since is being read (review #3179).
    fun canSendNow() = page.reading == 0 && !page.sending && page.status != TerminalStatus.Exited && reply.text.isNotBlank()
    fun stopsNow() = simple && page.status == TerminalStatus.Working && page.permissions.isEmpty() && reply.text.isBlank() && !page.sending
    val canSend = canSendNow()
    val stops = stopsNow()

    suspend fun send(text: String, sealed: Boolean) {
        // The files it takes: none joins while it is on its way (lead #3182), so these are the ones its answer empties.
        val tokens = page.draftFiles.filter { text.contains(it.token) }.map { it.token }
        if (page.send(text, sealed, fromBox = true)) {
            // What went leaves the box with its placeholders; what was typed on meanwhile stays (review #3211).
            val now = reply.text.toString()
            val left = TerminalDraft.afterSent(text, now, tokens)
            if (left != now) reply.become(left, (reply.selection.end - (now.length - left.length)).coerceIn(0, left.length))
            if (sealed) sealing = false
        }
    }

    fun close(deleteRecord: Boolean = false) {
        scope.launch {
            if (page.close(deleteRecord)) {
                model.terminals.remove(page.id)
                nav.pop()
            }
        }
    }

    // MARK: links

    /** A path on the screen: opened in-page with [MacFilesSheet] without popping the terminal. */
    fun showInFiles(hit: ScreenLink) {
        val first = (listOf(hit.link) + hit.alternates).firstNotNullOfOrNull { (it as? TappedLink.File)?.path } ?: return
        presentMacFiles(start = com.agentswitch.kit.api.MacPath.parent(first) ?: workdir, file = first)
    }

    fun openOnPhone(address: String) {
        try {
            context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(address)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        } catch (e: Exception) {
            page.error = e.message ?: e.toString()
        }
    }

    /**
     * One of a link's actions. A web address opens in the phone's browser (the Mac's shared browser is not on the phone
     * yet); a Mac file's `Open in Browser` does nothing yet; a copy is said on the screen for a moment.
     */
    fun run(action: LinkAction, hit: ScreenLink) {
        val link = hit.link
        when (action) {
            LinkAction.ShowInFiles -> showInFiles(hit)
            LinkAction.Copy -> {
                (context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager).setPrimaryClip(ClipData.newPlainText("link", link.text))
                say(LinkAction.copied(link))
            }
            LinkAction.OpenInSafari -> link.safari?.let { openOnPhone(it) }
            LinkAction.OpenInBrowser -> if (link is TappedLink.Web) openOnPhone(link.address)
        }
    }

    /**
     * A tap on the screen: on a link (or within a finger's slop of one), it opens — also when the program tracks the
     * mouse, which would only get a click it has no use for. Else a click there when the program tracks the mouse
     * (Claude Code's full screen: its options), the keyboard staying as it is; else the keyboard goes away.
     */
    fun tapped(x: Float, y: Float) {
        page.userActed()
        val hit = page.screen.link(x, y, workdir, tap = true)
        if (hit != null) {
            page.screen.flash(hit)
            run(hit.link.actions[0], hit)
            return
        }
        val cell = page.screen.clickCell(x, y)
        if (cell != null) scope.launch { page.click(cell.first, cell.second) } else hideKeyboard()
    }

    fun anchorOf(hit: ScreenLink): Rect {
        val f = page.screen.frame(hit)
        return Rect(f.left + screenOrigin.x, f.top + screenOrigin.y, f.right + screenOrigin.x, f.bottom + screenOrigin.y)
    }

    /** A press held on a link: its menu by it (its whole address, then its actions). */
    fun held(x: Float, y: Float) {
        val hit = page.screen.link(x, y, workdir) ?: return
        page.screen.flash(hit)
        linkMenu = LinkMenu(hit, anchorOf(hit))
    }

    fun wheel(up: Boolean, count: Int) {
        page.wheel(up, count)
        if (!page.wheelWorks) return
        wheeled += if (up) count else -count
        wheelStamp += 1
    }

    // MARK: the model, its level, Daybreak

    val daybreak: Boolean? = page.daybreakNow ?: listed.daybreak
    val activeProfileId = listed.profile?.id ?: "default"
    val keyModels = model.terminals.list?.profileModelList(page.harness, activeProfileId)
    val modelOptions = keyModels?.models ?: model.terminals.list?.models?.get(page.harness) ?: emptyList()
    val currentModel = RecordDisplay.model(now = page.modelNow ?: listed.modelNow, record = record.usage?.model, started = listed.model)
    val currentModelDisplay = RecordDisplay.modelDisplay(currentModel, modelOptions)
    val currentEffort = EffortDisplay.level(asked = page.effortAsked, record = record.usage?.effort, started = listed.effort)
    val levelTaken = TerminalModelMenu.levelTakenWhileWorking(page.harness, listed.sets)
    val effortLevels = EffortDisplay.levelsCurrent(model.terminals.list, page.harness, currentModel, activeProfileId)
    val slidesEffort = levelTaken != null && page.status != TerminalStatus.Exited && effortLevels.isNotEmpty()
    val resting = page.status == TerminalStatus.Idle && page.permissions.isEmpty()
    val answering = page.status == TerminalStatus.Waiting || page.permissions.isNotEmpty()
    val daybreakClash: String? = run {
        val on = daybreak
        if (on == null || keyModels != null || page.status == TerminalStatus.Exited) null
        else TerminalDaybreak.clash(model.terminals.list?.models?.get(page.harness)?.firstOrNull { RecordDisplay.isCurrent(it, currentModel) }, on, currentModelDisplay)
    }

    fun modelAction(option: TerminalModelOption) = PixelBox.Action((if (RecordDisplay.isCurrent(option, currentModel)) "✓ " else "") + option.name) {
        scope.launch {
            if (page.setModel(option.id) == null) return@launch
            // The list says which model it is on once the agent has said (the stream does at once, where it can).
            delay(1000)
            model.terminals.refreshList(model.api)
        }
    }

    fun openModelMenu(anchor: Rect) {
        val offer = TerminalModelMenu.offer(page.harness, listed.sets, page.status == TerminalStatus.Exited, resting, modelOptions, if (keyModels != null) null else daybreak)
        val word = EffortDisplay.word(page.harness)
        val wide = 320.dp
        menu = when (offer) {
            TerminalModelMenu.Ended -> PageMenu(null, anchor, wide, listOf(PixelBox.Action("终端已结束", enabled = false) {}))
            is TerminalModelMenu.Models -> {
                val head = when (page.harness) {
                    "claude-code" -> "Model · Claude Code 会把它记成新会话的默认模型"
                    "grok" -> "Model · Grok 会把它记成新会话的默认模型"
                    "agy", "antigravity" -> "Model · Antigravity 会把它记成新会话的默认模型"
                    else -> "Model"
                }
                val older = offer.options.filter { it.older }
                val rows = offer.options.filter { !it.older }.map(::modelAction) +
                    (if (older.isEmpty()) emptyList() else listOf(PixelBox.Action("Older ▸") {
                        menu = PageMenu("Older", anchor, PixelBox.menuWidth, older.map(::modelAction))
                    }))
                PageMenu(head, anchor, 264.dp, rows)
            }
            TerminalModelMenu.Busy -> PageMenu("Model", anchor, wide, listOf(PixelBox.Action("它正在工作或等待回答，结束后再切换", enabled = false) {}))
            TerminalModelMenu.Picker -> {
                val rows = ArrayList<PixelBox.Action>()
                rows += PixelBox.Action(if (page.harness == "codex") "Model and Reasoning in Terminal…" else "Choose in Terminal…") {
                    if (resting) {
                        show(TerminalViewMode.Terminal)
                        scope.launch { page.send(RecordDisplay.modelPicker(page.harness), sealed = false, fromBox = false) }
                    }
                }
                EffortDisplay.picker(page.harness)?.let { picker ->
                    rows += PixelBox.Action("$word in Terminal…") {
                        if (resting) {
                            show(TerminalViewMode.Terminal)
                            scope.launch { page.send(picker, sealed = false, fromBox = false) }
                        }
                    }
                }
                PageMenu(null, anchor, wide, rows)
            }
        }
    }

    fun openDaybreakMenu(anchor: Rect) {
        val on = daybreak ?: return
        val rows = if (answering) listOf(PixelBox.Action("它正在等待回答，回答后再调整", enabled = false) {})
        else listOf(true, false).map { want ->
            PixelBox.Action((if (want == on) "✓ " else "") + (if (want) "On" else "Off")) { scope.launch { page.setDaybreak(want) } }
        }
        menu = PageMenu(TerminalDaybreak.note, anchor, 264.dp, rows)
    }

    // MARK: the page's menu

    fun openMoreMenu(anchor: Rect) {
        val rows = ArrayList<PixelBox.Action>()
        rows += PixelBox.Action(if (simple) "Terminal View" else "Simple View") { show(if (simple) TerminalViewMode.Terminal else TerminalViewMode.Simple) }
        if (simple) {
            rows += PixelBox.Action(if (verbose) "Transcript: Normal" else "Transcript: Verbose") {
                verbose = !verbose
                settings.putBool("record.verbose", verbose)
            }
            if (record.hasSession && (page.harness == "claude-code" || page.harness == "codex")) {
                rows += PixelBox.Action("Changes") {
                    val session = recordSession
                    if (session != null) nav.present("changes") { ChangesSheet(harness = listed.harness, session = session, work = null) }
                }
            }
        } else {
            // The pinch changes the text size too; these are for a hand that cannot pinch.
            rows += PixelBox.Action("Larger Text") { page.screen.setFontSize(page.screen.fontSize + 1); settings.putFloat("terminal.fontSize", page.screen.fontSize) }
            rows += PixelBox.Action("Smaller Text") { page.screen.setFontSize(page.screen.fontSize - 1); settings.putFloat("terminal.fontSize", page.screen.fontSize) }
        }
        // On an older build of its agent, as its row in the list (lead #4183).
        if (page.id !in model.terminals.restarting && page.status != TerminalStatus.Exited) {
            if (listed.restartPending) rows += PixelBox.Action("Cancel Restart") { restarts.cancel(page.id) }
            else if (listed.outdated) rows += PixelBox.Action(RestartWords.one) { restarts.ask(listOf(page.id), RestartWords.one) }
        }
        // Its folder, where the agent works now (docs/files-v0.md §12.4.1): opened in-page over the terminal.
        rows += PixelBox.Action("Show in Files") { hideKeyboard(); presentMacFiles(start = workdir) }
        rows += PixelBox.Action("Rename") { renaming = true }
        rows += PixelBox.Action("Close", PixelBox.Action.Role.Destructive) {
            if (page.status == TerminalStatus.Exited && !canDeleteRecord) close() else confirmClose = true
        }
        // `Restart on New Version` whole (the usual menu cuts it).
        menu = PageMenu(null, anchor, if (rows.any { it.label == RestartWords.one }) 240.dp else PixelBox.menuWidth, rows)
    }

    fun openPlusMenu(anchor: Rect) {
        val rows = ArrayList<PixelBox.Action>()
        // While a reply is on its way, said at once rather than after something is picked (lead #3182).
        if (context.packageManager.hasSystemFeature(PackageManager.FEATURE_CAMERA_ANY)) rows += PixelBox.Action("Camera", icon = "camera") { if (!refused()) { hideKeyboard(); capture() } }
        rows += PixelBox.Action("Photos", icon = "photo.on.rectangle") { if (!refused()) { hideKeyboard(); pickPhotos.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageOnly)) } }
        rows += PixelBox.Action("Files", icon = "folder") { if (!refused()) { hideKeyboard(); pickFiles.launch(arrayOf("*/*")) } }
        // The Mac's own files, as a sheet at this terminal's folder; what is picked lands in this reply box.
        rows += PixelBox.Action("Files on Mac", icon = "laptopcomputer") { if (!refused()) { hideKeyboard(); presentMacFiles() } }
        rows += PixelBox.Action("Paste Image", icon = "doc.on.clipboard") { pasteImages() }
        // The keys are out of the way under the record until they are wanted.
        if (simple) rows += PixelBox.Action(if (showKeys) "Hide Keys" else "Keys", icon = "keyboard") { showKeys = !showKeys }
        menu = PageMenu(null, anchor, PixelBox.menuWidth, rows)
    }

    // A restart that went through a moment after the page opened: the page goes on in the other terminal.
    LaunchedEffect(demoScreen) {
        if (demoScreen == "terminalpagefollow" && page.id == "a1b2c3d4") {
            model.terminals.restarting = setOf(page.id)
            delay(6_000)
            model.terminals.restarted = mapOf(page.id to "e5f6a7b8")
            model.terminals.restarting = emptySet()
        }
    }

    // MARK: boxes

    PixelBoxEffect(menu, { menu = null }) { PixelBox(head = it.head, cancel = null, actions = it.actions, anchor = it.anchor, width = it.width) }
    RestartBoxes(restarts, model.session)
    PixelBoxEffect(confirmClose, { confirmClose = false }) {
        val actions = ArrayList<PixelBox.Action>()
        if (canDeleteRecord) actions += PixelBox.Action("Delete Record", PixelBox.Action.Role.Destructive) { close(deleteRecord = true) }
        actions += PixelBox.Action("Close", PixelBox.Action.Role.Primary) { close() }
        PixelBox(
            head = "Close", tone = PixelBox.Tone.Red,
            message = "关闭「${page.name}」？" + (if (canDeleteRecord) "程序将结束并从列表移除。会话记录默认保留，之后可继续；删除记录后无法恢复。" else "程序将结束并从列表移除；会话记录保留，之后可继续。"),
            actions = actions,
        )
    }
    PixelBoxEffect(linkMenu, { linkMenu = null }) { menuOf ->
        val link = menuOf.hit.link
        PixelBox(
            head = link.text, cancel = null,
            actions = link.actions.map { action -> PixelBox.Action(action.label(link)) { run(action, menuOf.hit) } },
            anchor = menuOf.anchor, width = 264.dp,
        )
    }
    if (renaming) RenameDialog(page.name, onSave = { name -> renaming = false; scope.launch { page.rename(name) } }, onCancel = { renaming = false })

    // What the Files tab handed over for this terminal, taken as the page appears or as it arrives (once a reply on its
    // way has gone: lead #3182).
    val handoff = model.files.handoff
    LaunchedEffect(handoff, page.sending) {
        if (handoff != null && handoff.terminal == id && !page.sending) {
            model.files.handoff = null
            takeMacFiles(handoff.picks)
        }
    }

    // MARK: demo

    LaunchedEffect(demoScreen) {
        when (demoScreen) {
            "filessheet" -> { delay(1500); presentMacFiles() }
            "terminalsealed" -> {
                reply.become("my password is hunter2", 22)
                // After the page has come in, as a tap on the lock would: the box glitches open.
                delay(3000)
                sealing = true
            }
            "terminalslash" -> reply.become("/co", 3)
            "terminalkeyboard" -> { delay(2000); focusReply() }
            "terminalclose" -> { delay(2000); confirmClose = true }
            // A link held, as a long press on the address in the demo's screen would open its menu.
            "terminallink" -> {
                delay(2500)
                val links = page.screen.links(workdir)
                val hit = links.firstOrNull { it.link is TappedLink.Web } ?: links.firstOrNull() ?: return@LaunchedEffect
                page.screen.flash(hit)
                linkMenu = LinkMenu(hit, anchorOf(hit))
            }
            // The rest of the path cut over two lines, tapped (`gn/concepts/split.html`): its flash. (Over here it would then
            // leave for the Files tab, which is not what a still picture wants.)
            "terminalpath" -> {
                delay(2500)
                page.screen.links(workdir).lastOrNull { it.link is TappedLink.File }?.let { page.screen.flash(it) }
            }
            "simplepaste" -> {
                delay(1500)
                DemoData.pasteBoardImage?.let { addFiles(listOf(UploadFile("pasted.png", "image/png", it))) }
            }
            "simplesubagentsheet" -> {
                val demoSubs = DemoData.subagents(demoScreen)
                fetchedSubagents = demoSubs
                val runningIds = demoSubs.filter { it.isRunning }.map { it.id }
                openSubagent = SubagentOpenRequest(
                    id = runningIds.firstOrNull() ?: "sub-2",
                    scope = SubagentSheetScope.Running(runningIds),
                )
            }
            "simplesubagentsheetturn", "simplesubagent404" -> {
                val demoSubs = DemoData.subagents(demoScreen)
                fetchedSubagents = demoSubs
                openSubagent = SubagentOpenRequest(
                    id = "sub-2",
                    scope = SubagentDisplay.turnScope("sub-2", listOf("sub-1", "sub-2", "sub-3"), demoSubs),
                )
            }
        }
    }

    // MARK: the page

    val bodyGround = if (simple) Theme.base else Color.Black
    Box(Modifier.fillMaxSize()) {
        Column(Modifier.fillMaxSize().background(bodyGround).imePadding()) {
            PageBar(
                ground = bodyGround, title = TerminalTree.lastComponent(workdir), git = model.terminals.git[workdir]?.said, status = status,
                statusWord = if (page.permissions.isEmpty()) page.status.label else "Waiting", mark = restartMark, simple = simple,
                from = from, onBack = { nav.pop() }, onToggle = { show(if (simple) TerminalViewMode.Terminal else TerminalViewMode.Simple) }, onMore = { openMoreMenu(it) },
            )
            // The connection, under the title as on the lists (user #2488): once it has not been well for a second.
            if (model.showsConnectionLine) ConnectionBanner(Modifier.padding(horizontal = Theme.Space.l, vertical = Theme.Space.xs))
            Box(Modifier.weight(1f).fillMaxWidth()) {
                if (simple) {
                    RecordTextSized(textStep) {
                        androidx.compose.runtime.CompositionLocalProvider(LocalOpenMacFile provides { file -> hideKeyboard(); presentMacFiles(start = file.folder, file = file.path) }) {
                            TerminalRecordView(
                                page, record, listed, model.terminals.git[workdir]?.said, verbose, openTerminal = { show(TerminalViewMode.Terminal) },
                                modelName = currentModelDisplay,
                                subagents = mergedSubagents,
                                onOpenSubagent = { req -> hideKeyboard(); openSubagent = req },
                                showInlineLiveSubagents = false,
                                modifier = Modifier.fillMaxSize(),
                            )
                        }
                    }
                    // What the page says for a moment, over the record as over the screen (a picture refused while a reply
                    // goes, lead #3182).
                    said?.let { Box(Modifier.align(Alignment.BottomCenter).padding(bottom = 10.dp)) { Chip(it.words) } }
                } else {
                    ScreenBody(page, wheeled, said?.words, onOrigin = { screenOrigin = it }, onTap = ::tapped, onHold = ::held, onWheel = ::wheel,
                        onPinchEnded = { settings.putFloat("terminal.fontSize", it) })
                }
            }
            Controls(
                page = page, record = record, simple = simple, ground = if (simple) Theme.base else page.ground, reply = reply,
                sealing = sealing, onCloseSealing = { sealing = false }, replying = replying, onFocus = { replying = it }, focus = focus, canSend = canSend, stops = stops,
                showKeys = showKeys || prompting, prompting = prompting,
                onHideKeyboard = { hideKeyboard() }, onKey = { key -> scope.launch { page.press(key) } },
                onSend = { scope.launch { if (stopsNow()) page.press(TerminalKey.Esc) else if (canSendNow()) send(reply.text.toString(), sealed = false) } },
                onSendSealed = { scope.launch { if (canSendNow()) send(reply.text.toString(), sealed = true) } },
                onPlus = { openPlusMenu(it) }, onImages = if (sealing) null else ({ uris -> takeOffered(uris) }),
                onSuggest = { text -> reply.become(text, text.length); focusReply() },
                modelLabel = listOfNotNull(currentModelDisplay ?: "Model", if (slidesEffort) null else currentEffort?.let(EffortDisplay::name)).joinToString(" · "),
                mode = RecordDisplay.mode(record.mode) ?: RecordDisplay.mode(listed.mode) ?: listed.mode.replaceFirstChar { it.uppercase() },
                onModelMenu = { openModelMenu(it) },
                effort = if (!slidesEffort) null else EffortLine(
                    label = currentEffort?.let(EffortDisplay::name) ?: EffortDisplay.word(page.harness), levels = effortLevels, level = currentEffort,
                    locked = if (answering) "它正在等待回答，回答后再调整。" else if (levelTaken != true && page.status != TerminalStatus.Idle) "它正在工作，结束后再调整。" else null,
                    note = EffortDisplay.persistenceNote(page.harness),
                    heading = EffortDisplay.word(page.harness), choose = { level -> scope.launch { page.setEffort(level) } },
                    autoOpen = demoScreen == "simpleeffort",
                ),
                daybreakLabel = if (daybreak != null && page.status != TerminalStatus.Exited) TerminalDaybreak.word(daybreak) else null,
                onDaybreakMenu = { openDaybreakMenu(it) },
                daybreakClash = if (simple) daybreakClash else null,
                usage = RecordDisplay.usageLine(record.usage, page.meter, System.currentTimeMillis()), hasDaybreak = daybreak != null,
                suggestion = page.suggestion?.takeIf { !sealing && reply.text.isEmpty() && page.status == TerminalStatus.Idle && it.isNotEmpty() },
                runningSubagents = runningSubagents,
                onOpenSubagents = if (runningSubagents.isNotEmpty()) ({
                    hideKeyboard()
                    openSubagent = SubagentOpenRequest(
                        id = runningSubagents.first().id,
                        scope = SubagentSheetScope.Running(runningSubagents.map { it.id }),
                    )
                }) else null,
            )
        }
        val activeSheet = openSubagent
        if (simple && activeSheet != null && recordSession != null) {
            RecordTextSized(textStep) {
                androidx.compose.runtime.CompositionLocalProvider(LocalOpenMacFile provides { file -> hideKeyboard(); presentMacFiles(start = file.folder, file = file.path) }) {
                    SubagentSheetOverlay(
                        harness = listed.harness,
                        sessionId = recordSession,
                        initialId = activeSheet.id,
                        scope = activeSheet.scope,
                        subagents = mergedSubagents,
                        onRefreshSubagents = { refreshSubagents() },
                        onDismiss = { openSubagent = null },
                        demoRecord = if (demo) ({ subId -> if (demoScreen == "simplesubagent404") null else DemoData.subagentRecord(subId) }) else null,
                    )
                }
            }
        }
    }
}

// MARK: the bar

/**
 * The page's bar (the navigation bar of the iPhone's page): back, the folder the agent works in now with its git, the
 * terminal's status under it (as the Mac window's title, terminal-v0 §1, 2026-10-01, user: 手机上的标题栏没变; the
 * terminal's name stays on its row in the list), the switch between the two views, and `⋯`. `ground`: black over the
 * terminal's own screen. The shared `NavBar` has one string for its title; this one is two lines of its own.
 */
@Composable
private fun PageBar(
    ground: Color, title: String, git: String?, status: TerminalStatus, statusWord: String, mark: String?, simple: Boolean,
    from: String, onBack: () -> Unit, onToggle: () -> Unit, onMore: (Rect) -> Unit,
) {
    val classic = LocalLook.current.isClassic
    val holidayDecor = simple && Theme.hasHolidayDecor
    var more by remember { mutableStateOf(Rect.Zero) }
    Column(Modifier.fillMaxWidth().background(ground)) {
        Box(Modifier.fillMaxWidth()) {
            if (holidayDecor) ChristmasBarBackdrop(Modifier.matchParentSize())
            Box(Modifier.fillMaxWidth().windowInsetsPadding(WindowInsets.statusBars)) {
                // 48dp, or as tall as its name and state are at a larger text size (lead #3334). Where the state would be cut,
                // back is its arrow alone, and Git shows only beside a name it leaves whole (lead #3400).
                PageBarLayout(
                    back = { Box(Modifier.padding(start = 8.dp)) { BarBack(onBack, from) } },
                    arrow = { Box(Modifier.padding(start = 8.dp)) { BarBack(onBack, from, showWord = false) } },
                    middle = {
                        Box(Modifier.padding(horizontal = 4.dp), contentAlignment = Alignment.Center) {
                            Column(Modifier.glitch(status, whenChanged = { it == TerminalStatus.Waiting || it == TerminalStatus.Exited }), horizontalAlignment = Alignment.CenterHorizontally) {
                                NameAndGit(
                                    name = { Text(title, color = Theme.ink, style = plain(17, FontWeight.SemiBold), maxLines = 1, overflow = TextOverflow.Ellipsis) },
                                    git = git?.let { { Text(it, color = Theme.secondaryInk, style = mono(12), maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.padding(bottom = 1.dp)) } },
                                )
                                Row(Modifier.padding(top = 1.dp).asksWholeWidth(), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(5.dp)) {
                                    PageStatusMark(status)
                                    Text(lookWord(statusWord), color = Theme.secondaryInk, style = mono(11), maxLines = 1)
                                    if (mark != null) Text("· $mark", color = Theme.waiting, style = mono(11), maxLines = 1, overflow = TextOverflow.Ellipsis)
                                }
                            }
                        }
                    },
                    buttons = {
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            // The other view of the same session (simple-view-v0 §1).
                            BarButton(onToggle, if (simple) "terminal view" else "simple view") {
                                val tint = if (classic) Theme.signal else Theme.ink
                                if (simple) {
                                    if (classic) TerminalGlyph(tint) else PixelIconView(PixelIcon.terminalInline, tier = PixelIcon.Tier.Nav, color = tint)
                                } else {
                                    if (classic) AlignLeftGlyph(tint) else PixelIconView(PixelIcon.record, tier = PixelIcon.Tier.Nav, color = tint)
                                }
                            }
                            Box(Modifier.padding(end = 4.dp).onGloballyPositioned { more = it.boundsInRoot() }) {
                                BarButton({ onMore(more) }, "more") {
                                    val tint = if (classic) Theme.signal else Theme.ink
                                    if (classic) EllipsisGlyph(tint) else PixelIconView(PixelIcon.more, tier = PixelIcon.Tier.Nav, color = tint)
                                }
                            }
                        }
                    },
                )
            }
        }
        if (holidayDecor) ChristmasFairyLightsBar() else HairRule()
    }
}

/**
 * The page bar's row: back, the middle (name and state), the two buttons, as a `Row` with the middle weighted laid them
 * out. Back says `Terminals` where the middle then still has room for the whole name and the whole state line (what
 * it asks as its least width), else it is its arrow alone (`arrow`; the one not used is composed but never placed, so
 * neither drawn nor read): Git gives way first, then back's word, and only then is the name cut (lead #3417). The row is
 * 48dp, or as tall as the middle, back or a button (lead #3422; the classic `‹` asks only down to its baseline).
 */
@Composable
private fun PageBarLayout(back: @Composable () -> Unit, arrow: @Composable () -> Unit, middle: @Composable () -> Unit, buttons: @Composable () -> Unit) {
    Layout(contents = listOf(back, arrow, middle, buttons), modifier = Modifier.fillMaxWidth()) { (word, bare, mid, end), constraints ->
        val width = constraints.maxWidth
        val endWidth = end.sumOf { it.maxIntrinsicWidth(Constraints.Infinity) }
        val least = mid.maxOfOrNull { it.minIntrinsicWidth(Constraints.Infinity) } ?: 0
        val withWord = word.sumOf { it.maxIntrinsicWidth(Constraints.Infinity) }
        val start = if (least <= width - withWord - endWidth) word else bare
        val startWidth = if (start === word) withWord else bare.sumOf { it.maxIntrinsicWidth(Constraints.Infinity) }
        val midWidth = (width - startWidth - endWidth).coerceAtLeast(0)
        val mids = mid.map { it.measure(Constraints.fixedWidth(midWidth)) }
        val tallest = (start + end).maxOfOrNull { it.maxIntrinsicHeight(Constraints.Infinity) } ?: 0
        val height = constraints.constrainHeight(maxOf(48.dp.roundToPx(), mids.maxOfOrNull { it.height } ?: 0, tallest))
        val sides = Constraints(maxWidth = width, maxHeight = height)
        val starts = start.map { it.measure(sides) }
        val ends = end.map { it.measure(sides) }
        fun half(space: Int) = (space / 2f).roundToInt()
        layout(width, height) {
            var x = 0
            starts.forEach { it.placeRelative(x, half(height - it.height)); x += it.width }
            mids.forEach { it.placeRelative(x, half(height - it.height)) }
            ends.forEach { it.placeRelative(width - it.width, half(height - it.height)) }
        }
    }
}

/**
 * The name, and Git beside it (bottoms lined up, 6dp apart) where both fit whole; else the name alone with the room,
 * cut with `…` if it must: Git gives way first (lead #3400). Its least width (`minIntrinsicWidth`) is the name whole,
 * so the bar gives up back's word before the name is cut (lead #3417).
 */
@Composable
private fun NameAndGit(name: @Composable () -> Unit, git: (@Composable () -> Unit)?) {
    Layout(contents = listOf(name, git ?: {}), measurePolicy = NameAndGitPolicy)
}

private object NameAndGitPolicy : MultiContentMeasurePolicy {
    override fun MeasureScope.measure(measurables: List<List<Measurable>>, constraints: Constraints): MeasureResult {
        val (name, git) = measurables
        val gap = 6.dp.roundToPx()
        val gitWidth = git.sumOf { it.maxIntrinsicWidth(Constraints.Infinity) }
        val nameWidth = name.sumOf { it.maxIntrinsicWidth(Constraints.Infinity) }
        val both = git.isNotEmpty() && nameWidth + gap + gitWidth <= constraints.maxWidth
        val gits = if (both) git.map { it.measure(Constraints(maxWidth = constraints.maxWidth)) } else emptyList()
        val taken = gits.sumOf { it.width + gap }
        val names = name.map { it.measure(Constraints(maxWidth = (constraints.maxWidth - taken).coerceAtLeast(0))) }
        val height = (names + gits).maxOfOrNull { it.height } ?: 0
        val width = names.sumOf { it.width } + taken
        return layout(width, height) {
            var x = 0
            names.forEach { it.placeRelative(x, height - it.height); x += it.width + gap }
            gits.forEach { it.placeRelative(x, height - it.height) }
        }
    }

    override fun IntrinsicMeasureScope.minIntrinsicWidth(measurables: List<List<IntrinsicMeasurable>>, height: Int) =
        measurables.first().sumOf { it.maxIntrinsicWidth(height) }

    override fun IntrinsicMeasureScope.maxIntrinsicWidth(measurables: List<List<IntrinsicMeasurable>>, height: Int): Int {
        val (name, git) = measurables
        return name.sumOf { it.maxIntrinsicWidth(height) } + git.sumOf { it.maxIntrinsicWidth(height) + 6.dp.roundToPx() }
    }

    override fun IntrinsicMeasureScope.minIntrinsicHeight(measurables: List<List<IntrinsicMeasurable>>, width: Int) =
        measurables.flatten().maxOfOrNull { it.minIntrinsicHeight(width) } ?: 0

    override fun IntrinsicMeasureScope.maxIntrinsicHeight(measurables: List<List<IntrinsicMeasurable>>, width: Int) =
        measurables.flatten().maxOfOrNull { it.maxIntrinsicHeight(width) } ?: 0
}

@Composable
private fun BarButton(onClick: () -> Unit, label: String, content: @Composable () -> Unit) {
    Box(
        Modifier.size(width = 44.dp, height = 48.dp)
            .clickable(role = Role.Button, onClickLabel = label, onClick = onClick)
            .semantics { contentDescription = label },
        contentAlignment = Alignment.Center,
    ) { content() }
}

/** `TerminalStatusMark`: a spinner at work, a blinking amber square waiting, a hollow one when ended, a green one idle. */
@Composable
private fun PageStatusMark(status: TerminalStatus) {
    when (status) {
        TerminalStatus.Working -> BrailleSpinner()
        TerminalStatus.Waiting -> if (LocalLook.current.isClassic) ClassicWaitingDot() else PixelSprite(PixelArt.square, pixel = 2.dp, color = Theme.waiting, modifier = Modifier.waitingBlink())
        TerminalStatus.Exited -> PixelSprite(PixelArt.hollow, pixel = 2.dp, color = Theme.inkDim)
        else -> PixelSprite(PixelArt.square, pixel = 2.dp, color = Theme.done)
    }
}

// MARK: the screen's body

/** The program's own screen, with what floats over it. */
@Composable
private fun ScreenBody(
    page: TerminalPageModel, wheeled: Int, said: String?, onOrigin: (Offset) -> Unit, onTap: (Float, Float) -> Unit, onHold: (Float, Float) -> Unit,
    onWheel: (Boolean, Int) -> Unit, onPinchEnded: (Float) -> Unit,
) {
    val ground = page.ground
    Box(Modifier.fillMaxSize().background(Color.Black)) {
        Box(Modifier.fillMaxSize().background(ground).screenRefresh(page.snapshots, ground)) {
            TerminalScreen(page.screen, Modifier.fillMaxSize(), onPinchEnded = onPinchEnded, onWheel = onWheel, onTap = onTap, onHold = onHold, onOrigin = onOrigin)
            if (wheeled != 0) Box(Modifier.align(Alignment.CenterEnd).padding(end = 8.dp)) { Chip("Wheel ${if (wheeled > 0) "↑" else "↓"} ${abs(wheeled)}") }
            if (said != null) Box(Modifier.align(Alignment.BottomCenter).padding(bottom = 10.dp)) { Chip(said) }
            page.away?.let { TerminalAwayCover(page, it) }
        }
        if (!page.drawn && page.away == null) {
            Row(Modifier.align(Alignment.TopCenter).padding(top = 60.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                BrailleSpinner(color = Theme.secondaryInk)
                Text("Connecting", color = Theme.secondaryInk, style = mono(12))
            }
        }
        Column(Modifier.align(Alignment.TopCenter).padding(horizontal = Theme.Space.m).padding(top = Theme.Space.s), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            for (p in page.permissions) {
                androidx.compose.runtime.key(p.id) {
                    if (p.isQuestion) TerminalQuestionCard(page, p) else TerminalPermissionCard(page, p)
                }
            }
        }
    }
}

/** A few words over the screen for a moment: the wheel's notches, `Link Copied`. */
@Composable
private fun Chip(words: String) {
    val light = Color(0xFFE8E8E8)
    Text(words, Modifier.background(Color.Black).border(1.dp, light, RectangleShape).padding(horizontal = 6.dp, vertical = 2.dp), color = light, style = mono(11))
}

// MARK: keys and reply

private class EffortLine(
    val label: String, val levels: List<String>, val level: String?, val locked: String?, val heading: String, val choose: (String) -> Unit,
    val note: String? = null,
    /** The sample screen `simpleeffort`: the popover opens by itself after 2 s. */
    val autoOpen: Boolean = false,
)

@Composable
private fun Controls(
    page: TerminalPageModel, record: SessionRecordModel, simple: Boolean, ground: Color,
    reply: TextFieldState, sealing: Boolean, onCloseSealing: () -> Unit,
    replying: Boolean, onFocus: (Boolean) -> Unit, focus: FocusRequester, canSend: Boolean, stops: Boolean,
    showKeys: Boolean, prompting: Boolean, onHideKeyboard: () -> Unit, onKey: (TerminalKey) -> Unit,
    onSend: () -> Unit, onSendSealed: () -> Unit, onPlus: (Rect) -> Unit, onImages: ((List<Uri>) -> Unit)?,
    onSuggest: (String) -> Unit, modelLabel: String, mode: String, onModelMenu: (Rect) -> Unit, effort: EffortLine?,
    daybreakLabel: String?, onDaybreakMenu: (Rect) -> Unit, daybreakClash: String?, usage: com.agentswitch.kit.feed.UsageLine, hasDaybreak: Boolean, suggestion: String?,
    runningSubagents: List<SubagentSummary> = emptyList(), onOpenSubagents: (() -> Unit)? = null,
) {
    val classic = LocalLook.current.isClassic
    val suggestions = if (sealing) emptyList() else SlashCommand.matching(reply.text.toString(), page.commands)
    val commandsMissing = !sealing && page.commandsUnavailable && reply.text.startsWith("/") && reply.text.none { it.isWhitespace() }
    Column(Modifier.fillMaxWidth().background(ground).navigationBarsPadding()) {
        if (suggestions.isNotEmpty()) SuggestionList(suggestions) { c -> onSuggest("/${c.name} ") }
        if (suggestion != null) OfferedRow(suggestion) { onSuggest(suggestion) }
        if (commandsMissing) {
            Text(
                "命令补全需要更新 Mac 上的 AgentSwitch。", Modifier.fillMaxWidth().background(Theme.raised).padding(horizontal = Theme.Space.l, vertical = 8.dp),
                color = Theme.secondaryInk, style = plain(13),
            )
        }
        // Classic Simple View floats the dock seamlessly over the paper ground without a harsh full-width divider;
        // Pixel look and raw terminal keep the crisp 1dp boundary.
        if (!classic || !simple) HairRule() else Spacer(Modifier.height(4.dp))
        page.error?.let { error ->
            DockErrorBanner(
                error = error,
                onDismiss = { page.error = null },
                modifier = Modifier.padding(horizontal = Theme.Space.l).padding(top = 4.dp, bottom = 2.dp).glitch(error, onAppear = true),
            )
        }
        if (simple) TasksRow(record.plan)
        if (simple && runningSubagents.isNotEmpty() && onOpenSubagents != null) {
            SubagentsDockRow(runningSubagents, onOpen = onOpenSubagents)
        }
        if (!simple || showKeys) {
            Row(Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()).padding(horizontal = Theme.Space.l, vertical = 8.dp), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                if (replying) KeyCapBox(onHideKeyboard, label = "收起键盘") { color -> KeyboardGlyph(color) }
                for ((key, label) in keys) KeyCap(label, { onKey(key) }, solid = key == TerminalKey.Enter, enabled = page.status != TerminalStatus.Exited)
            }
        } else if (!classic) {
            Spacer(Modifier.height(8.dp))
        }
        Composer(page, simple, sealing, onCloseSealing, reply, focus, onFocus, canSend, stops, onSend, onSendSealed, onPlus, onImages)
        page.sealedNote?.let { note ->
            Text(note, Modifier.fillMaxWidth().padding(horizontal = Theme.Space.l).padding(bottom = 6.dp), color = Theme.secondaryInk, style = mono(11))
        }
        // Codex's Daybreak switch and the model it is on do not go together: its next turn would not start, and only
        // its own screen would say so (docs/simple-view-v0.md §5.8).
        if (daybreakClash != null) {
            Text(daybreakClash, Modifier.fillMaxWidth().padding(horizontal = Theme.Space.l).padding(bottom = 6.dp), color = Theme.waiting, style = plain(13))
        }
        if (simple) SessionLine(page, mode, modelLabel, onModelMenu, effort, daybreakLabel, onDaybreakMenu, usage, hasDaybreak)
    }
}

/**
 * Pinned strip right above the composer when sub-agents are actively running, so live progress is never scrolled out
 * of sight by new messages in the main transcript (aligned with Mac & iOS v2).
 */
@Composable
private fun SubagentsDockRow(subagents: List<SubagentSummary>, onOpen: () -> Unit) {
    val classic = LocalLook.current.isClassic
    val countLabel = if (subagents.size == 1) "1 subagent running" else "${subagents.size} subagents running"
    val names = subagents.joinToString(", ") { it.displayName }
    Row(
        Modifier.fillMaxWidth()
            .clickable(remember { MutableInteractionSource() }, null, role = Role.Button, onClickLabel = "View running subagents", onClick = onOpen)
            .padding(horizontal = Theme.Space.l, vertical = if (classic) 4.dp else 6.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        Row(Modifier.weight(1f), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            if (classic) {
                Box(Modifier.size(6.dp).background(Theme.busy.copy(alpha = 0.85f), CircleShape))
            } else {
                Box(Modifier.size(5.dp).background(Theme.busy))
            }
            Text(
                countLabel,
                color = Theme.ink,
                style = if (classic) plain(13, FontWeight.SemiBold) else mono(12, FontWeight.SemiBold),
                maxLines = 1,
                softWrap = false,
            )
            if (names.isNotEmpty()) {
                Text("·", color = Theme.inkDim, style = if (classic) plain(13) else mono(12), maxLines = 1)
                Text(
                    names,
                    Modifier.weight(1f, fill = false),
                    color = Theme.secondaryInk,
                    style = if (classic) plain(13) else mono(12),
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
            Text(
                lookWord("View"),
                color = Theme.ink,
                style = if (classic) plain(13, FontWeight.Medium) else mono(12, FontWeight.Medium),
                maxLines = 1,
            )
            if (classic) SmallChevronRightGlyph(Theme.inkDim) else Text(">", color = Theme.inkDim, style = mono(12))
        }
    }
}

/**
 * One box for both ways of replying, so switching keeps the text and the keyboard as they were (one text field, never
 * swapped): typed as it is; or, in the sealed box, the desktop's sealed composer (ui-v0 §7.4) — a framed box with a
 * signal head bar naming the terminal and a hard dithered shadow, glitching as it opens; the reply then goes through
 * the sealer and the box closes. (The lock that opens it is gone with the gate from terminals, docs/profiles-v0.md §8:
 * only the sample screen `terminalsealed` opens it.)
 */
@Composable
private fun Composer(
    page: TerminalPageModel, simple: Boolean, sealing: Boolean, onCloseSealing: () -> Unit, reply: TextFieldState,
    focus: FocusRequester, onFocus: (Boolean) -> Unit, canSend: Boolean, stops: Boolean, onSend: () -> Unit, onSendSealed: () -> Unit,
    onPlus: (Rect) -> Unit, onImages: ((List<Uri>) -> Unit)?,
) {
    val classic = LocalLook.current.isClassic
    val radius = Theme.Radius.bubble
    var plus by remember { mutableStateOf(Rect.Zero) }
    val unifiedCapsule = classic && simple && !sealing
    Column {
        if (page.draftFiles.isNotEmpty()) DraftStrip(page) { d ->
            val text = TerminalDraft.remove(d.token, reply.text.toString())
            reply.become(text, minOf(reply.selection.end, text.length))
            page.removeDraftFile(d)
        }
        Box(
            Modifier.padding(
                start = if (sealing || unifiedCapsule) Theme.Space.l else 0.dp,
                end = if (sealing) Theme.Space.l + 6.dp else if (unifiedCapsule) Theme.Space.l else 0.dp,
                top = if (unifiedCapsule) 5.dp else 0.dp,
                bottom = if (sealing) Theme.Space.m + 6.dp else if (unifiedCapsule) 6.dp else Theme.Space.s,
            ).glitch(sealing),
        ) {
            if (sealing) DitherShadow(Modifier.matchParentSize().offset(6.dp, 6.dp))
            val capsuleShape = RoundedCornerShape(24.dp)
            Column(
                if (unifiedCapsule) {
                    Modifier.fillMaxWidth()
                        .shadow(
                            elevation = if (Theme.isDark) 0.dp else 1.5.dp,
                            shape = capsuleShape,
                            ambientColor = Color.Black.copy(alpha = 0.08f),
                            spotColor = Color.Black.copy(alpha = 0.08f),
                        )
                        .clip(capsuleShape)
                        .background(Theme.panel, capsuleShape)
                        .border(1.dp, Theme.line, capsuleShape)
                } else {
                    Modifier.grounded(if (sealing) (if (classic) Theme.panel else Theme.base) else Color.Transparent, 14.dp)
                        .framed(if (sealing) (if (classic) Theme.line else Theme.ink) else Color.Transparent, 14.dp)
                },
            ) {
                if (sealing) {
                    // The head: black on the signal colour; in the classic look the lock in the accent and plain words.
                    Row(
                        Modifier.fillMaxWidth().height(if (classic) 34.dp else 26.dp).background(if (classic) Color.Transparent else Theme.signal).padding(start = if (classic) 12.dp else 8.dp),
                        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        val ink = if (classic) Theme.ink else Color.Black
                        PixelSprite(PixelArt.lock, pixel = 2.dp, color = if (classic) Theme.signal else Color.Black, strength = 1f, shadow = false, picture = ShadedSprite.lockSmall, onDark = false)
                        Text("Sealed → ${page.name}", Modifier.weight(1f), color = ink, style = mono(12, if (classic) FontWeight.SemiBold else FontWeight.Normal), maxLines = 1, overflow = TextOverflow.Ellipsis)
                        Box(Modifier.size(width = 28.dp, height = 26.dp).clickable(role = Role.Button, onClickLabel = "cancel", onClick = onCloseSealing).semantics { contentDescription = "cancel" }, contentAlignment = Alignment.Center) { CrossGlyph(ink, 15.dp) }
                    }
                }
                Row(
                    Modifier.fillMaxWidth()
                        .padding(horizontal = if (unifiedCapsule) 6.dp else if (sealing) 0.dp else Theme.Space.l)
                        .padding(top = if (unifiedCapsule) 5.dp else if (sealing) 4.dp else 0.dp, bottom = if (unifiedCapsule) 5.dp else 0.dp),
                    verticalAlignment = Alignment.Bottom,
                    horizontalArrangement = Arrangement.spacedBy(if (unifiedCapsule) 4.dp else Theme.Space.s),
                ) {
                    if (!sealing) {
                        // Pictures and files for the agent: their paths go into its prompt (Claude Code: [Image #n]); write on and send.
                        val enabled = !page.sending && page.status != TerminalStatus.Exited
                        Box(
                            Modifier.onGloballyPositioned { plus = it.boundsInRoot() }.then(
                                when {
                                    unifiedCapsule -> Modifier.size(34.dp)
                                    classic -> Modifier.size(width = 34.dp, height = 38.dp)
                                    else -> Modifier.size(38.dp).border(1.dp, Theme.line, RectangleShape)
                                },
                            ).clickable(enabled, role = Role.Button, onClickLabel = "attach") { onPlus(plus) }
                                .semantics { contentDescription = "attach" }
                                .alpha(if (enabled) 1f else 0.4f),
                            contentAlignment = Alignment.Center,
                        ) {
                            when {
                                unifiedCapsule -> BarePlusGlyph(Theme.ink.copy(alpha = 0.65f))
                                classic -> PlusCircleGlyph(Theme.ink.copy(alpha = 0.72f))
                                else -> PixelIconView(PixelIcon.plus, tier = PixelIcon.Tier.Inline, color = Theme.ink.copy(alpha = 0.72f))
                            }
                        }
                    }
                    // A framed line; a unified floating capsule in Classic Simple View, or a round field in raw Terminal.
                    Box(
                        Modifier.weight(1f).then(
                            if (unifiedCapsule) {
                                Modifier.heightIn(min = 34.dp).padding(horizontal = 2.dp, vertical = 5.dp)
                            } else {
                                Modifier.grounded(if (classic && !sealing) Theme.raised else Color.Transparent, radius)
                                    .framed(if (sealing || classic) Color.Transparent else Theme.line, radius)
                                    .padding(horizontal = if (classic && !sealing) 14.dp else 12.dp, vertical = 9.dp)
                            },
                        ),
                        contentAlignment = Alignment.CenterStart,
                    ) {
                        ReplyBox(
                            state = reply, prompt = if (sealing) "Message" else if (unifiedCapsule) "Reply..." else "回复", monospaced = sealing,
                            minLines = if (sealing) 2 else 1, maxLines = if (sealing) 6 else 5, focus = focus, onFocus = onFocus, onImages = onImages,
                            modifier = Modifier.fillMaxWidth(),
                        )
                    }
                    if (!sealing) {
                        if (unifiedCapsule) {
                            val active = canSend || page.sending || stops
                            val fill = if (active) Theme.ink else Theme.ink.copy(alpha = 0.12f)
                            val iconTint = if (active) Theme.base else Theme.inkDim
                            Box(
                                Modifier.size(34.dp)
                                    .clip(CircleShape)
                                    .background(fill, CircleShape)
                                    .clickable(enabled = active, role = Role.Button, onClickLabel = if (stops) "stop" else "send", onClick = onSend)
                                    .semantics { contentDescription = if (stops) "stop" else "send" },
                                contentAlignment = Alignment.Center,
                            ) {
                                when {
                                    page.sending -> BrailleSpinner(color = iconTint)
                                    stops -> Box(Modifier.size(11.dp).background(iconTint, RoundedCornerShape(2.dp)))
                                    else -> ArrowUpGlyph(iconTint)
                                }
                            }
                        } else {
                            SquareIconButton(onSend, if (stops) "stop" else "send", active = canSend || page.sending || stops) { color ->
                                when {
                                    page.sending -> BrailleSpinner(color = Theme.base)
                                    stops -> if (classic) Box(Modifier.size(13.dp).background(color, RoundedCornerShape(2.dp))) else PixelIconView(PixelIcon.stop, tier = PixelIcon.Tier.Inline, color = color)
                                    classic -> ArrowUpGlyph(color)
                                    else -> PixelIconView(PixelIcon.send, tier = PixelIcon.Tier.Inline, color = color)
                                }
                            }
                        }
                    }
                }
                if (sealing) {
                    Row(Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 10.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(Theme.Space.s)) {
                        Text("凭据在 Mac 上换成密文后再交给 agent", Modifier.weight(1f), color = Theme.secondaryInk, style = plain(12), maxLines = 1, overflow = TextOverflow.Ellipsis)
                        if (page.sending) {
                            Box(Modifier.background(Theme.fill).padding(horizontal = 12.dp, vertical = 10.dp)) { BrailleSpinner(color = Theme.base) }
                        } else {
                            SquareButton("Send", onSendSealed, prominent = true, expand = false, enabled = canSend)
                        }
                    }
                }
            }
        }
    }
}

/**
 * The reply's files above the box: the picture (or the file's name), its number as the placeholder says, × to take it
 * out (its placeholder goes too).
 */
@Composable
private fun DraftStrip(page: TerminalPageModel, remove: (TerminalPageModel.DraftFile) -> Unit) {
    Row(
        Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()).padding(horizontal = Theme.Space.l).padding(top = 10.dp, bottom = 8.dp),
        horizontalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        for (d in page.draftFiles) {
            androidx.compose.runtime.key(d.id) {
                Box {
                    Column(verticalArrangement = Arrangement.spacedBy(3.dp)) {
                        Box(
                            Modifier.size(48.dp).clip(RectangleShape).border(1.dp, if (d.sensitive) Theme.waiting else Theme.line, RectangleShape),
                            contentAlignment = Alignment.Center,
                        ) {
                            val thumbnail = d.thumbnail
                            if (thumbnail != null) Image(thumbnail.asImageBitmap(), null, Modifier.fillMaxSize(), contentScale = ContentScale.Crop)
                            else FileGlyph(d.isFolder, Theme.ink.copy(alpha = 0.7f))
                        }
                        // A file of the Mac's: `on Mac` (not sent, its path goes); one that may hold a password, the amber mark (docs/files-v0.md §4).
                        Row(Modifier.widthIn(max = 96.dp), horizontalArrangement = Arrangement.spacedBy(3.dp)) {
                            if (d.sensitive) Text("!", color = Theme.waiting, style = mono(11, FontWeight.Bold))
                            Text(if (d.isImage) "#${d.number}" else "#${d.number} ${d.name}", color = Theme.secondaryInk, style = mono(11), maxLines = 1, overflow = TextOverflow.Ellipsis)
                        }
                        if (d.macPath != null) Text("on Mac", color = Theme.inkDim, style = mono(11))
                    }
                    val classic = LocalLook.current.isClassic
                    Box(
                        Modifier.align(Alignment.TopEnd).offset(x = 6.dp, y = (-6).dp).size(18.dp)
                            .background(Theme.ink, if (classic) CircleShape else RectangleShape)
                            .clickable(role = Role.Button, onClickLabel = "remove ${d.token}") { remove(d) }
                            .semantics { contentDescription = "remove ${d.token}" },
                        contentAlignment = Alignment.Center,
                    ) { CrossGlyph(Theme.base, 11.dp) }
                }
            }
        }
    }
}

/** What `/` may be: tap one to put it in the box (a space after it, ready for arguments). */
@Composable
private fun SuggestionList(suggestions: List<SlashCommand>, pick: (SlashCommand) -> Unit) {
    Column(Modifier.fillMaxWidth().background(Theme.raised)) {
        HairRule()
        for (c in suggestions) {
            Row(
                Modifier.fillMaxWidth().clickable(role = Role.Button) { pick(c) }.padding(horizontal = Theme.Space.l, vertical = 8.dp),
                verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                Text("/${c.name}", color = Theme.ink, style = mono(13, FontWeight.Medium), maxLines = 1)
                Text(c.description, Modifier.weight(1f), color = Theme.secondaryInk, style = plain(12), maxLines = 1, overflow = TextOverflow.Ellipsis)
                if (c.source != "builtin") Text(c.source, color = Theme.inkDim, style = mono(11))
            }
        }
    }
}

/** One line over the reply box: a tap writes it in, yours to change or send. */
@Composable
private fun OfferedRow(text: String, use: () -> Unit) {
    Column(Modifier.fillMaxWidth().background(Theme.raised)) {
        HairRule()
        Row(
            Modifier.fillMaxWidth().clickable(role = Role.Button, onClickLabel = "use suggestion", onClick = use).padding(horizontal = Theme.Space.l, vertical = 9.dp),
            verticalAlignment = Alignment.Top, horizontalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            Text(text, Modifier.weight(1f), color = Theme.secondaryInk, style = plain(15), maxLines = 2, overflow = TextOverflow.Ellipsis)
            Text(lookWord("Use"), color = Theme.inkDim, style = mono(11))
        }
    }
}

// MARK: under the reply box

/** Under the reply box in the simple view: how it asks, the model, how full its context is. */
@Composable
private fun SessionLine(
    page: TerminalPageModel, mode: String, modelLabel: String, onModelMenu: (Rect) -> Unit, effort: EffortLine?,
    daybreakLabel: String?, onDaybreakMenu: (Rect) -> Unit, usage: com.agentswitch.kit.feed.UsageLine, hasDaybreak: Boolean,
) {
    val classic = LocalLook.current.isClassic
    val tertiary = Theme.inkDim
    Row(
        Modifier.fillMaxWidth()
            .padding(horizontal = if (classic) Theme.Space.l + 4.dp else Theme.Space.l)
            .padding(bottom = if (classic) 8.dp else 6.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        Row(
            Modifier.weight(1f),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(if (classic) 12.dp else 6.dp),
        ) {
            // Skipping every permission is said in the colour of a warning (2026-10-07, as on the Mac).
            Text(
                mode,
                color = if (mode == "Bypass") Theme.failed else if (classic) Theme.secondaryInk else tertiary,
                style = if (classic) plain(12, FontWeight.Medium) else mono(11),
                maxLines = 1,
            )
            if (!classic) Text("·", color = tertiary, style = mono(11))
            Box(Modifier.weight(1f, fill = false)) { MenuWord(modelLabel, page.changingModel, onModelMenu) }
            if (effort != null) {
                if (!classic) Text("·", color = tertiary, style = mono(11))
                EffortButton(effort)
            }
            if (daybreakLabel != null) {
                if (!classic) Text("·", color = tertiary, style = mono(11))
                MenuWord(daybreakLabel, false, onDaybreakMenu)
            }
        }
        // With Codex's Daybreak switch in the row there is no room for the word: the figure alone. With the account's
        // allowances the whole line has one of its own, below.
        val context = usage.context
        if (context != null && usage.limits.isEmpty()) {
            Text(
                if (!hasDaybreak) context else context.removePrefix("Context "),
                color = tertiary,
                style = if (classic) plain(12) else mono(11),
                maxLines = 1,
            )
        }
    }
    if (usage.limits.isNotEmpty()) UsageFoot(usage)
}

/**
 * How full the context is and the account's allowances (docs/simple-view-v0.md §5.25; the Mac's `UsageFoot`):
 * `Context 28% · 5h 12% · 7d 84%`, one near its end in the colour of what needs you.
 */
@Composable
private fun UsageFoot(usage: com.agentswitch.kit.feed.UsageLine) {
    val classic = LocalLook.current.isClassic
    val tertiary = Theme.inkDim
    val parts = listOfNotNull(usage.context?.let { it to false }) + usage.limits.map { it.text to it.near }
    Text(
        androidx.compose.ui.text.buildAnnotatedString {
            parts.forEachIndexed { i, (text, near) ->
                if (i > 0) append(" · ")
                if (near) withStyle(androidx.compose.ui.text.SpanStyle(color = Theme.waiting)) { append(text) } else append(text)
            }
        },
        Modifier.fillMaxWidth().padding(horizontal = if (classic) Theme.Space.l + 4.dp else Theme.Space.l).padding(bottom = 6.dp),
        color = tertiary, style = if (classic) plain(11) else mono(11), maxLines = 1, overflow = TextOverflow.Ellipsis, textAlign = androidx.compose.ui.text.style.TextAlign.End,
    )
}

/** A word that opens a menu, with its ▾ in Pixel look (quiet word button in Classic). */
@Composable
private fun MenuWord(word: String, busy: Boolean, open: (Rect) -> Unit) {
    val classic = LocalLook.current.isClassic
    var bounds by remember { mutableStateOf(Rect.Zero) }
    Row(
        Modifier.onGloballyPositioned { bounds = it.boundsInRoot() }
            .clickable(remember { MutableInteractionSource() }, null, role = Role.Button) { open(bounds) }
            .padding(top = 4.dp, bottom = 4.dp, end = if (classic) 2.dp else 8.dp),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(3.dp),
    ) {
        if (busy) BrailleSpinner(color = Theme.secondaryInk)
        Text(
            word, Modifier.widthIn(max = 220.dp), color = Theme.secondaryInk,
            style = if (classic) plain(12, FontWeight.Medium) else mono(12, FontWeight.Medium), maxLines = 1, overflow = TextOverflow.Ellipsis,
        )
        if (!classic) DownGlyph(Theme.secondaryInk)
    }
}

/** How hard it thinks, and a slider to change it (2026-10-07, user: 思考强度改成滑块调节), in a popover over the word. */
@Composable
private fun EffortButton(line: EffortLine) {
    val classic = LocalLook.current.isClassic
    var open by remember { mutableStateOf(false) }
    LaunchedEffect(line.autoOpen) { if (line.autoOpen) { delay(2000); open = true } }
    Box {
        Row(
            Modifier.clickable(remember { MutableInteractionSource() }, null, role = Role.Button) { open = true }
                .padding(top = 4.dp, bottom = 4.dp, end = if (classic) 2.dp else 8.dp),
            verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(3.dp),
        ) {
            Text(
                line.label, color = Theme.secondaryInk,
                style = if (classic) plain(12, FontWeight.Medium) else mono(12, FontWeight.Medium), maxLines = 1,
            )
            if (!classic) DownGlyph(Theme.secondaryInk)
        }
        if (open) {
            Popup(popupPositionProvider = AbovePopup, onDismissRequest = { open = false }, properties = PopupProperties(focusable = true)) {
                val classic = LocalLook.current.isClassic
                Box(
                    Modifier.then(if (classic) Modifier.clip(androidx.compose.foundation.shape.RoundedCornerShape(12.dp)).background(Theme.panel) else Modifier.background(Theme.base).border(1.dp, Theme.ink, RectangleShape))
                        .width(228.dp).padding(horizontal = 14.dp, vertical = 12.dp),
                ) {
                    EffortPicker(levels = line.levels, level = line.level, enabled = line.locked == null, note = line.locked ?: line.note, choose = line.choose) {
                        Text(lookWord(line.heading), color = Theme.ink, style = mono(13, FontWeight.SemiBold))
                    }
                }
            }
        }
    }
}

private object AbovePopup : PopupPositionProvider {
    override fun calculatePosition(anchorBounds: IntRect, windowSize: IntSize, layoutDirection: LayoutDirection, popupContentSize: IntSize): IntOffset {
        val x = anchorBounds.left.coerceIn(8, maxOf(8, windowSize.width - popupContentSize.width - 8))
        val y = (anchorBounds.top - popupContentSize.height - 4).coerceAtLeast(0)
        return IntOffset(x, y)
    }
}

// MARK: renaming

/** `Rename`: the terminal's name, empty to go back to its automatic one. The system's own kind of dialog, in the look's frame. */
@Composable
private fun RenameDialog(current: String, onSave: (String) -> Unit, onCancel: () -> Unit) {
    var text by remember { mutableStateOf(TextFieldValue(current, TextRange(current.length))) }
    val focus = remember { FocusRequester() }
    val classic = LocalLook.current.isClassic
    LaunchedEffect(Unit) { focus.requestFocus() }
    Dialog(onDismissRequest = onCancel, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        Box(Modifier.padding(horizontal = 28.dp)) {
            if (!classic) DitherShadow(Modifier.matchParentSize().offset(6.dp, 6.dp))
            Column(
                Modifier.fillMaxWidth().grounded(Theme.base, 14.dp).framed(if (classic) Theme.line else Theme.ink, 14.dp).padding(16.dp),
                verticalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                Text("Rename", color = Theme.ink, style = mono(14, FontWeight.SemiBold))
                Column {
                    androidx.compose.foundation.text.BasicTextField(
                        value = text, onValueChange = { text = it }, singleLine = true, textStyle = plain(16).copy(color = Theme.ink),
                        cursorBrush = androidx.compose.ui.graphics.SolidColor(Theme.signal), modifier = Modifier.fillMaxWidth().focusRequester(focus),
                        decorationBox = { inner ->
                            Box(Modifier.padding(vertical = 6.dp)) {
                                if (text.text.isEmpty()) Text("名称（留空恢复自动命名）", color = Theme.inkDim, style = plain(16), maxLines = 1)
                                inner()
                            }
                        },
                    )
                    HairRule()
                }
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(Theme.Space.m)) {
                    SquareButton("Cancel", onCancel, Modifier.weight(1f))
                    SquareButton("Save", { onSave(text.text.trim()) }, Modifier.weight(1f), prominent = true)
                }
            }
        }
    }
}

// MARK: what the pickers bring

/** Files picked in the system's picker: read whole; one over the limit is not read at all (its name is given back). */
internal fun readFiles(context: Context, uris: List<Uri>): Pair<List<UploadFile>, List<String>> {
    val files = ArrayList<UploadFile>()
    val skipped = ArrayList<String>()
    for (uri in uris) {
        val (name, size) = nameAndSize(context, uri)
        val label = name ?: uri.lastPathSegment ?: "file"
        if (size > PendingAttachment.maxFileBytes) { skipped.add(label); continue }
        val data = try { context.contentResolver.openInputStream(uri)?.use { it.readBytes() } } catch (_: Exception) { null }
        if (data == null || data.size > PendingAttachment.maxFileBytes) { skipped.add(label); continue }
        val type = context.contentResolver.getType(uri) ?: "application/octet-stream"
        files.add(UploadFile(label, type, data))
    }
    return files to skipped
}

/** The clipboard's pictures (`pastedImages`): those read, and how many it holds that could not be. */
internal class PastedImages(val files: List<UploadFile>, val unreadable: Int) {
    /** What to say when not all came, or none was there (lead #3171); null when all came. */
    val said: String? get() = PastedWords.clipboard(files.size, unreadable)
}

/** Images on the clipboard, as the files they are sent as (the `+` menu's `Paste Image`; the keyboard's own offer goes through `ReplyBox`). */
internal suspend fun pastedImages(context: Context): PastedImages {
    // The clipboard is read where the user is (the main thread); the pictures off it (review #3153).
    val clip = (context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager).primaryClip ?: return PastedImages(emptyList(), 0)
    val all = (0 until clip.itemCount).mapNotNull { clip.getItemAt(it).uri }
    // A picture, or what may be one: an address whose kind is not told is most often another app's own that this one
    // may not open (lead #3171): tried, and said when it does not read, not taken for "no picture".
    val read = withContext(Dispatchers.IO) { givenPictures(context, all) { i -> if (all.size == 1) "pasted" else "pasted-${i + 1}" } }
    return PastedImages(read.files, read.unreadable)
}

/**
 * Pictures given by their addresses (the clipboard's, the keyboard's), read through this phone's content resolver
 * (`GivenPictures`, review #3255): each kind asked once, nothing thrown let out, only what reads as a picture taken.
 * Off the main thread.
 */
internal fun givenPictures(context: Context, uris: List<Uri>, othersUnreadable: Boolean = false, name: (Int) -> String): GivenPictures.Read {
    val resolver = context.contentResolver
    return GivenPictures.read(
        uris, typeOf = { resolver.getType(it) }, bytesOf = { uri -> resolver.openInputStream(uri)?.use { it.readBytes() } },
        pictureType = ImagePrep::pictureType, extension = { MimeTypeMap.getSingleton().getExtensionFromMimeType(it) },
        name = name, othersUnreadable = othersUnreadable,
    )
}

/** `record.textStep` as a whole number, whichever way the Settings page keeps it. */
private fun readStep(settings: com.agentswitch.android.AppSettings): Int = try {
    settings.float(RecordTextSize.key, 0f).toInt()
} catch (_: Exception) {
    settings.string(RecordTextSize.key)?.toIntOrNull() ?: 0
}

// MARK: glyphs (the classic look's line icons, and what the pixel look has no character for)

@Composable
private fun CrossGlyph(color: Color, size: Dp) {
    if (LocalLook.current.isClassic) {
        Canvas(Modifier.size(size * 0.6f)) {
            val w = 1.8.dp.toPx()
            drawLine(color, Offset(0f, 0f), Offset(this.size.width, this.size.height), w, StrokeCap.Round)
            drawLine(color, Offset(this.size.width, 0f), Offset(0f, this.size.height), w, StrokeCap.Round)
        }
    } else {
        PixelIconView(PixelIcon.close, tier = PixelIcon.Tier.Micro, color = color)
    }
}

@Composable
private fun DownGlyph(color: Color) {
    if (LocalLook.current.isClassic) {
        Canvas(Modifier.size(width = 8.dp, height = 5.dp)) {
            val w = 1.6.dp.toPx()
            drawLine(color, Offset(0f, 0f), Offset(size.width / 2, size.height), w, StrokeCap.Round)
            drawLine(color, Offset(size.width, 0f), Offset(size.width / 2, size.height), w, StrokeCap.Round)
        }
    } else {
        PixelIconView(PixelIcon.chevronDown, tier = PixelIcon.Tier.Micro, color = color)
    }
}

@Composable
private fun KeyboardGlyph(color: Color) {
    if (!LocalLook.current.isClassic) {
        PixelIconView(PixelIcon.keyboardHide, tier = PixelIcon.Tier.Inline, color = color)
        return
    }
    // `keyboard.chevron.compact.down`: a keyboard's key rows with a chevron under them.
    Canvas(Modifier.size(width = 22.dp, height = 18.dp)) {
        val w = 1.4.dp.toPx()
        drawRoundRect(color, Offset(w / 2, w / 2), Size(size.width - w, size.height * 0.62f), CornerRadius(2.dp.toPx()), Stroke(w))
        val dot = 1.6.dp.toPx()
        for (r in 0 until 2) for (c in 0 until 5) drawRect(color, Offset(4.dp.toPx() + c * 3.2.dp.toPx(), 3.5.dp.toPx() + r * 3.6.dp.toPx()), Size(dot, dot))
        drawLine(color, Offset(size.width * 0.32f, size.height * 0.82f), Offset(size.width * 0.5f, size.height * 0.98f), w, StrokeCap.Round)
        drawLine(color, Offset(size.width * 0.68f, size.height * 0.82f), Offset(size.width * 0.5f, size.height * 0.98f), w, StrokeCap.Round)
    }
}

@Composable
private fun BarePlusGlyph(color: Color) {
    Canvas(Modifier.size(16.dp)) {
        val w = 1.6.dp.toPx()
        drawLine(color, Offset(0f, size.height / 2), Offset(size.width, size.height / 2), w, StrokeCap.Round)
        drawLine(color, Offset(size.width / 2, 0f), Offset(size.width / 2, size.height), w, StrokeCap.Round)
    }
}

@Composable
private fun SmallChevronRightGlyph(color: Color) {
    Canvas(Modifier.size(width = 6.dp, height = 10.dp)) {
        val w = 1.5.dp.toPx()
        drawLine(color, Offset(0f, 0f), Offset(size.width, size.height / 2), w, StrokeCap.Round)
        drawLine(color, Offset(size.width, size.height / 2), Offset(0f, size.height), w, StrokeCap.Round)
    }
}

@Composable
private fun PlusCircleGlyph(color: Color) {
    Canvas(Modifier.size(26.dp)) {
        val w = 1.2.dp.toPx()
        drawCircle(color, size.minDimension / 2 - w, style = Stroke(w))
        drawLine(color, Offset(size.width * 0.3f, size.height / 2), Offset(size.width * 0.7f, size.height / 2), w, StrokeCap.Round)
        drawLine(color, Offset(size.width / 2, size.height * 0.3f), Offset(size.width / 2, size.height * 0.7f), w, StrokeCap.Round)
    }
}

@Composable
private fun ArrowUpGlyph(color: Color) {
    Canvas(Modifier.size(15.dp)) {
        val w = 2.dp.toPx()
        drawLine(color, Offset(size.width / 2, size.height), Offset(size.width / 2, 0f), w, StrokeCap.Round)
        drawLine(color, Offset(size.width * 0.1f, size.height * 0.42f), Offset(size.width / 2, 0f), w, StrokeCap.Round)
        drawLine(color, Offset(size.width * 0.9f, size.height * 0.42f), Offset(size.width / 2, 0f), w, StrokeCap.Round)
    }
}

@Composable
private fun TerminalGlyph(color: Color) {
    // `terminal`: a rounded frame with a prompt.
    Canvas(Modifier.size(width = 24.dp, height = 18.dp)) {
        val w = 1.5.dp.toPx()
        drawRoundRect(color, Offset(w / 2, w / 2), Size(size.width - w, size.height - w), CornerRadius(3.dp.toPx()), Stroke(w))
        val p = Path().apply { moveTo(5.dp.toPx(), 5.dp.toPx()); lineTo(9.dp.toPx(), 9.dp.toPx()); lineTo(5.dp.toPx(), 13.dp.toPx()) }
        drawPath(p, color, style = Stroke(w, cap = StrokeCap.Round, join = StrokeJoin.Round))
        drawLine(color, Offset(11.dp.toPx(), 13.dp.toPx()), Offset(17.dp.toPx(), 13.dp.toPx()), w, StrokeCap.Round)
    }
}

@Composable
private fun AlignLeftGlyph(color: Color) {
    Canvas(Modifier.size(20.dp)) {
        val w = 1.8.dp.toPx()
        for ((i, f) in listOf(1f, 0.62f, 1f, 0.62f).withIndex()) {
            val y = size.height * (0.12f + i * 0.253f)
            drawLine(color, Offset(0f, y), Offset(size.width * f, y), w, StrokeCap.Round)
        }
    }
}

@Composable
private fun EllipsisGlyph(color: Color) {
    Canvas(Modifier.size(24.dp)) {
        val w = 1.5.dp.toPx()
        drawCircle(color, size.minDimension / 2 - w, style = Stroke(w))
        for (i in -1..1) drawCircle(color, 1.5.dp.toPx(), Offset(size.width / 2 + i * 5.dp.toPx(), size.height / 2))
    }
}

@Composable
private fun FileGlyph(folder: Boolean, color: Color) {
    if (!LocalLook.current.isClassic) {
        PixelIconView(if (folder) PixelIcon.folder else PixelIcon.doc, tier = PixelIcon.Tier.Inline, color = color)
        return
    }
    Canvas(Modifier.size(18.dp)) {
        val w = 1.3.dp.toPx()
        if (folder) {
            val p = Path().apply {
                moveTo(0f, size.height * 0.2f); lineTo(size.width * 0.38f, size.height * 0.2f); lineTo(size.width * 0.5f, size.height * 0.34f)
                lineTo(size.width, size.height * 0.34f); lineTo(size.width, size.height * 0.88f); lineTo(0f, size.height * 0.88f); close()
            }
            drawPath(p, color, style = Stroke(w, join = StrokeJoin.Round))
        } else {
            val p = Path().apply {
                moveTo(size.width * 0.15f, 0f); lineTo(size.width * 0.62f, 0f); lineTo(size.width * 0.88f, size.height * 0.26f)
                lineTo(size.width * 0.88f, size.height); lineTo(size.width * 0.15f, size.height); close()
            }
            drawPath(p, color, style = Stroke(w, join = StrokeJoin.Round))
        }
    }
}

/** The phone's bars read light while this page, a black one, is there. */
@Composable
internal fun DarkBarsEffect() {
    val view = LocalView.current
    DisposableEffect(Unit) {
        val controller = (view.context as? android.app.Activity)?.window?.let { WindowCompat.getInsetsController(it, view) }
        controller?.let(DarkBars::hold)
        onDispose { controller?.let(DarkBars::release) }
    }
}

/**
 * The phone's bars read light while any dark terminal page is there. Two are for a moment as a restarted terminal's
 * page gives way to the new one's (lead #4183): only the last to go puts the bars back as they were before the first.
 */
internal object DarkBars {
    private var pages = 0
    private var status = false
    private var navigation = false

    fun hold(controller: androidx.core.view.WindowInsetsControllerCompat) {
        if (pages == 0) {
            status = controller.isAppearanceLightStatusBars
            navigation = controller.isAppearanceLightNavigationBars
        }
        pages += 1
        controller.isAppearanceLightStatusBars = false
        controller.isAppearanceLightNavigationBars = false
    }

    fun release(controller: androidx.core.view.WindowInsetsControllerCompat) {
        pages -= 1
        if (pages > 0) return
        controller.isAppearanceLightStatusBars = status
        controller.isAppearanceLightNavigationBars = navigation
    }
}
