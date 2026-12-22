package com.agentswitch.android.rooms

import androidx.compose.foundation.content.hasMediaType
import androidx.compose.foundation.content.consume
import androidx.compose.foundation.content.contentReceiver
import android.content.Context
import android.graphics.Bitmap
import android.net.Uri
import android.util.LruCache
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.agentswitch.android.AppModel
import com.agentswitch.android.LocalAppModel
import com.agentswitch.android.LocalNav
import com.agentswitch.android.Nav
import com.agentswitch.android.design.BarBack
import com.agentswitch.android.design.BarWord
import com.agentswitch.android.design.BrailleSpinner
import com.agentswitch.android.design.CharMeter
import com.agentswitch.android.design.ClassicBar
import com.agentswitch.android.design.ClassicIcon
import com.agentswitch.android.design.ClassicIconKind
import com.agentswitch.android.design.LocalLook
import com.agentswitch.android.design.NavBar
import com.agentswitch.android.design.PlainField
import com.agentswitch.android.design.PixelIconView
import com.agentswitch.android.design.SquareButton
import com.agentswitch.android.design.Theme
import com.agentswitch.android.design.code
import com.agentswitch.android.design.framed
import com.agentswitch.android.design.grounded
import com.agentswitch.android.design.lookShape
import com.agentswitch.android.design.mono
import com.agentswitch.android.design.plain
import com.agentswitch.android.files.BarIcon
import com.agentswitch.android.files.BarMore
import com.agentswitch.android.files.MarkdownFileBody
import com.agentswitch.android.files.markdownOther
import com.agentswitch.android.files.FileGlyph
import com.agentswitch.android.files.FileKind
import com.agentswitch.android.files.FileKinds
import com.agentswitch.android.files.shareIntent
import com.agentswitch.android.files.viewFile
import com.agentswitch.android.platform.ImagePrep
import com.agentswitch.android.terminals.ZoomableImage
import com.agentswitch.android.terminals.readPicture
import com.agentswitch.android.terminals.readFiles
import com.agentswitch.android.terminals.pastedImages
import com.agentswitch.android.files.MacFilesSheet
import com.agentswitch.android.design.PixelBox
import com.agentswitch.android.design.PixelBoxEffect
import com.agentswitch.kit.files.PastedWords
import com.agentswitch.kit.files.UploadFile
import androidx.compose.ui.layout.boundsInRoot
import androidx.compose.ui.layout.onGloballyPositioned
import com.agentswitch.kit.api.APIError
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.FileRefusal
import com.agentswitch.kit.api.FileSize
import com.agentswitch.kit.api.RoomFilePath
import com.agentswitch.kit.design.PixelIcon
import com.agentswitch.kit.api.MacFileSource
import com.agentswitch.kit.api.maxFileDownload
import com.agentswitch.kit.api.roomFileContent
import com.agentswitch.kit.design.PixelArt
import com.agentswitch.kit.feed.MarkdownFile
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File
import java.time.LocalDateTime
import java.time.format.DateTimeFormatter
import com.agentswitch.android.files.rememberDownloads

// A room message's files as a chat draws them (2026-11-23, user: 会话发的图片、我发的图片要能在聊天页直接预览；文件要有
// 文件图标，点了能预览): a picture is shown in the timeline, any other file is a card with its kind's icon, its name
// and its size; a tap opens it — a picture whole, a text file as text, the rest handed to whatever app on the phone
// opens it. And the pictures picked on this phone for the next message, above the box.
//
// Where a file is read from: one in the room's shared folder through the room's own route (`/rooms/:id/files/content`,
// whatever the phone may see of the Mac's other files); one anywhere else on the Mac as the Files pages read it
// (`/files/thumbnail`, `/files/preview`, `/files/content`), which the Mac may refuse this phone.

/**
 * Counted up when another Mac is chosen and when a room is cleared: what was asked for before does not come among the
 * pictures of after (review #4518, #4633). Both counts only grow, so the same sum means neither happened.
 */
internal class PictureEras {
    private var macs = 0
    private val clearings = HashMap<String, Int>()

    @Synchronized fun of(room: String): Int = macs + (clearings[room] ?: 0)
    @Synchronized fun cleared(room: String) { clearings[room] = (clearings[room] ?: 0) + 1 }
    @Synchronized fun anotherMac() { macs += 1 }
}

/**
 * The timeline's pictures as they are drawn, small (the long side at most [side]), by room and by where the file is on
 * the Mac: read once, kept while there is room, so going up and down the timeline asks the Mac for nothing again.
 */
object RoomPictures {
    const val side = 960

    private val held = object : LruCache<String, Bitmap>(32 * 1024 * 1024) {
        override fun sizeOf(key: String, value: Bitmap): Int = value.byteCount
    }

    fun get(room: String, path: String): Bitmap? = held.get("$room\n$path")

    private val eras = PictureEras()

    /** Taken as a picture is asked for: [keep] takes it only while it is still so. */
    fun era(room: String): Int = eras.of(room)

    /** [asked]: the room's [era] in which the Mac was asked for it. */
    fun keep(room: String, path: String, bitmap: Bitmap, asked: Int) { if (asked == era(room)) held.put("$room\n$path", bitmap) }

    /** This phone's caches are cleared (Settings › Storage): read again as they show. */
    fun forget() = held.evictAll()

    /** A room's messages were cleared (user #4555): its pictures go with them; one said since is read again. */
    fun forget(room: String) {
        eras.cleared(room)
        for (key in held.snapshot().keys) if (key.startsWith("$room\n")) held.remove(key)
    }

    /** Another Mac is chosen: a room of the same number there may have another picture at the same place. */
    fun anotherMac() { eras.anotherMac(); forget() }
}

/**
 * A message's picture, small: from what is kept, else read from the Mac. Null when it can not be had; one the Mac
 * would not give (refused, gone, not a picture after all) is remembered in `noPicture` and not asked for again, one
 * that only failed on the way is asked for the next time it is drawn.
 */
suspend fun RoomPageModel.picture(app: AppModel, path: String): Bitmap? {
    if (past) return null
    val era = RoomPictures.era(id)
    RoomPictures.get(id, path)?.let { return it }
    try {
        val data = demoBytes[path] ?: pictureBytes(app.api, app.fileSource, path) ?: return null
        val bitmap = withContext(Dispatchers.Default) { ImagePrep.decode(data, RoomPictures.side) }
        if (past) return null
        if (bitmap == null) { noPicture[path] = true; return null }
        RoomPictures.keep(id, path, bitmap, era)
        return bitmap
    } catch (e: CancellationException) {
        throw e
    } catch (e: APIError.Http) {
        if (!past) noPicture[path] = true
        return null
    } catch (_: Exception) {
        return null
    }
}

/**
 * A picture's bytes: through the room, else as one of the Mac's files. [api] and [source] are the Mac's asked first, both
 * of them: its answer may come after another is chosen, and that one is not asked for a path of this one (review #4552).
 * Null then, and with nothing to ask.
 */
internal suspend fun RoomPageModel.pictureBytes(api: AgentSwitchAPI?, source: MacFileSource?, path: String): ByteArray? {
    val under = RoomFilePath.under(folder, path)
    if (api != null && under != null) {
        try {
            return api.roomFileContent(id, under)
        } catch (e: APIError.Http) {
            if (past) return null
            // Too large is too large; a Mac from before the room's route may still give it as one of its files.
            if (e.status == 413) throw e
            return (source ?: throw e).fileThumbnail(path)
        }
    }
    // Elsewhere: through the room first — a file a message came with, or one under a member's folder, which the room
    // gives whatever this phone may read of the Mac's other files (§9.3, user #934).
    val viaRoom = if (api == null) null else try { api.roomFileContent(id, path) } catch (e: CancellationException) { throw e } catch (_: Exception) { null }
    if (viaRoom != null) return viaRoom
    return if (past) null else source?.fileThumbnail(path)
}

/** Opens one of a room's files in a sheet over the page. */
fun Nav.openRoomFile(model: RoomPageModel, path: String) = present("roomfile:${model.id}:$path") { RoomFilePage(model, path) }

/** What a file is, in a word and a size: `PNG · 284 KB`. */
private fun facts(path: String, size: Long?): String {
    val name = RoomFilePath.name(path)
    val dot = name.lastIndexOf('.')
    val kind = if (dot > 0 && dot < name.length - 1 && name.length - dot <= 9) name.substring(dot + 1).uppercase() else "File"
    return listOfNotNull(kind, size?.let { FileSize.short(it) }).joinToString(" · ")
}

/** The files a message comes with, under its words: pictures shown, opened large with those around them ([viewPicture]), the rest as cards. */
@Composable
fun MessageFiles(model: RoomPageModel, files: List<String>, viewPicture: (String) -> Unit) {
    if (files.isEmpty()) return
    val nav = LocalNav.current
    Column(Modifier.padding(top = 3.dp, bottom = 2.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
        for (path in files) key(path) {
            if (RoomFilePath.isPicture(path)) MessagePicture(model, path) { viewPicture(path) }
            else RoomFileCard(path, model.listed(path)?.size) { nav.openRoomFile(model, path) }
        }
    }
}

private val pictureWidth = 220.dp
private val pictureHeight = 240.dp

/** A picture in the timeline: its proportions kept, no larger than a chat's picture is; its place held while it is read. */
@Composable
private fun MessagePicture(model: RoomPageModel, path: String, open: () -> Unit) {
    val app = LocalAppModel.current
    val classic = LocalLook.current.isClassic
    var bitmap by remember(path) { mutableStateOf(RoomPictures.get(model.id, path)) }
    /** It did not come this time. */
    var missed by remember(path) { mutableStateOf(false) }
    val size = model.listed(path)?.size
    val never = model.noPicture[path] == true || (size ?: 0) > AgentSwitchAPI.maxFileDownload
    LaunchedEffect(path, app.api, never) {
        if (bitmap != null || never) return@LaunchedEffect
        missed = false
        val got = model.picture(app, path)
        if (got == null) missed = true else { bitmap = got; model.picturesShown += 1 }
    }
    val shown = bitmap
    if (shown == null && (never || missed)) { RoomFileCard(path, size, open); return }
    val shape = lookShape(12.dp)
    val name = RoomFilePath.name(path)
    if (shown == null) {
        Box(Modifier.size(160.dp, 120.dp).grounded(Theme.raised, 12.dp).framed(Theme.line, 12.dp), contentAlignment = Alignment.Center) {
            BrailleSpinner(color = Theme.secondaryInk)
        }
        return
    }
    // As large as it is, within a chat picture's bounds; a very small one is not left a speck.
    val density = LocalDensity.current.density
    val w = shown.width / density
    val h = shown.height / density
    var scale = minOf(pictureWidth.value / w, pictureHeight.value / h, 1f)
    if (maxOf(w, h) * scale < 96f) scale = minOf(96f / maxOf(w, h), pictureWidth.value / w, pictureHeight.value / h)
    Image(
        shown.asImageBitmap(), contentDescription = name,
        Modifier.size((w * scale).coerceAtLeast(24f).dp, (h * scale).coerceAtLeast(24f).dp).clip(shape)
            .then(if (classic) Modifier else Modifier.border(1.dp, Theme.line, shape))
            .clickable(role = Role.Image, onClickLabel = "Open", onClick = open),
        contentScale = ContentScale.Crop,
    )
}

/** A file as a card: its kind's icon, its name, what it is and how large. */
@Composable
fun RoomFileCard(path: String, size: Long?, open: () -> Unit) {
    val classic = LocalLook.current.isClassic
    val name = RoomFilePath.name(path)
    Row(
        Modifier.widthIn(max = 280.dp).clip(lookShape(12.dp)).grounded(if (classic) Theme.raised else Color.Transparent, 12.dp).framed(Theme.line, 12.dp)
            .clickable(role = Role.Button, onClickLabel = "Open", onClick = open).padding(horizontal = 10.dp, vertical = 8.dp),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        FileGlyph(FileKinds.of(name), if (classic) Theme.signal else Theme.ink, side = 30.dp)
        Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Text(name, color = Theme.ink, style = if (classic) plain(14, FontWeight.Medium) else mono(13, FontWeight.Medium), maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
            Text(facts(path, size), color = Theme.secondaryInk, style = mono(11), maxLines = 1)
        }
    }
}

// MARK: - a file opened

/** The most of a text file shown as text. */
private const val maxText = 256 * 1024

/**
 * One of a room's files, whole, into [file] on this phone. One in the room's shared folder through the room's route;
 * elsewhere through the room first (a member's folder, a file a message came with), then as the Files pages read it.
 */
internal suspend fun RoomPageModel.fetchWhole(app: AppModel, path: String, file: File, progress: (Double) -> Unit) {
    if (past) throw APIError.Unreachable
    val api = app.api
    val source = app.fileSource
    val under = RoomFilePath.under(folder, path)
    if ((listed(path)?.size ?: 0) > AgentSwitchAPI.maxFileDownload) throw APIError.Http(413, FileRefusal.TooLarge.rawValue)
    val bytes = demoBytes[path] ?: when {
        api == null -> null
        under != null -> api.roomFileContent(id, under)
        else -> try { api.roomFileContent(id, path) } catch (e: CancellationException) { throw e } catch (_: Exception) { null }
    }
    if (past) throw APIError.Unreachable
    if (bytes != null) withContext(Dispatchers.IO) { file.writeBytes(bytes) }
    else (source ?: throw APIError.Unreachable).downloadFile(path, file, progress)
}

/** Why one of a room's files could not be had. */
internal fun fileWords(e: Exception, mac: String): String = when {
    e is APIError.Http && (e.status == 413 || e.detail == FileRefusal.TooLarge.rawValue) -> FileRefusal.TooLarge.sentence(mac)
    // The Files routes answer with a code; the room's route says why in its own words.
    else -> FileRefusal.of(e)?.sentence(mac) ?: (e.message ?: e.javaClass.simpleName)
}

/** The first `most` of a file as text, or null when it is not text (a zero byte in it). */
private fun textOf(file: File, most: Int = maxText): String? {
    val bytes = file.inputStream().use { input -> ByteArray(minOf(file.length(), most.toLong()).toInt()).also { var at = 0; while (at < it.size) { val n = input.read(it, at, it.size - at); if (n < 0) break; at += n } } }
    if (bytes.any { it == 0.toByte() }) return null
    return String(bytes, Charsets.UTF_8)
}

/**
 * One of a room's files, whole, in a sheet over the page: a picture fills it (pinch to zoom, double tap); a text file
 * is read as text; anything else is fetched with `Open Preview` and handed to the app on the phone that opens it — and
 * when none does, to `Share`. `Share` in the bar gives the fetched copy to the system's share sheet. A file over 25 MB
 * is not fetched. A Markdown file is shown rendered, its source a tap away; one it links to opens over it (`linked`).
 */
@Composable
fun RoomFilePage(model: RoomPageModel, path: String, linked: Boolean = false) {
    val app = LocalAppModel.current
    val nav = LocalNav.current
    val context = LocalContext.current
    val classic = LocalLook.current.isClassic
    val scope = rememberCoroutineScope()
    val mac = app.profile?.name ?: "Mac"
    val name = RoomFilePath.name(path)
    val kind = FileKinds.of(name)
    val under = RoomFilePath.under(model.folder, path)
    val demo = model.demoBytes[path]

    var size by remember { mutableStateOf(model.listed(path)?.size ?: demo?.size?.toLong()) }
    var copy by remember { mutableStateOf<File?>(null) }
    var picture by remember { mutableStateOf<Bitmap?>(null) }
    var text by remember { mutableStateOf<String?>(null) }
    var truncated by remember { mutableStateOf(false) }
    /** [text] is the whole of a Markdown file, to be shown rendered. */
    var markdown by remember { mutableStateOf(false) }
    var rendered by remember { mutableStateOf(true) }
    var loading by remember { mutableStateOf(true) }
    var downloading by remember { mutableStateOf<Double?>(null) }
    var failure by remember { mutableStateOf<String?>(null) }
    var unopenable by remember { mutableStateOf(false) }
    val tooLarge = (size ?: 0) > AgentSwitchAPI.maxFileDownload

    fun words(e: Exception): String = fileWords(e, mac)

    val downloads = rememberDownloads("room")

    /** The whole file on this phone, fetched once while the sheet is open; null and why when it can not be. */
    suspend fun whole(): File? {
        copy?.let { return it }
        if (tooLarge) return null
        downloading = 0.0
        try {
            val file = downloads.take(name) { to -> model.fetchWhole(app, path, to) { p -> downloading = p } }
            size = file.length()
            failure = null
            copy = file
            return file
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            failure = words(e)
            return null
        } finally {
            downloading = null
        }
    }

    LaunchedEffect(path) {
        // How large it is, where the room's folder says: a large one is not fetched just to be looked at.
        if (under != null && model.files == null) model.loadFiles(app.api)
        if (size == null) size = model.listed(path)?.size
        try {
            if (RoomFilePath.isPicture(path)) {
                val file = whole()
                if (file != null) picture = withContext(Dispatchers.IO) { ImagePrep.decode(file.readBytes(), 2048) }
            } else if (kind == FileKind.Code || kind == FileKind.Text) {
                if (demo != null || app.api != null) {
                    if ((size ?: 0) <= 4L * 1024 * 1024) {
                        val file = whole()
                        if (file != null) {
                            // A Markdown one whole, to be shown rendered (user #1764).
                            val whole = MarkdownFile.isMarkdown(path) && file.length() <= MarkdownFile.renderedUpTo
                            text = withContext(Dispatchers.IO) { textOf(file, if (whole) MarkdownFile.renderedUpTo.toInt() else maxText) }
                            truncated = !whole && file.length() > maxText
                            markdown = whole && text != null
                        }
                    }
                } else {
                    // Elsewhere on the Mac: its first part as the Files pages read it; what is not text is left to `Open Preview`.
                    val source = app.fileSource
                    if (source != null) {
                        try {
                            val preview = source.filePreview(path)
                            text = preview.text
                            truncated = preview.truncated
                            markdown = MarkdownFile.isMarkdown(path) && !preview.truncated
                            size = preview.size
                        } catch (e: CancellationException) {
                            throw e
                        } catch (e: Exception) {
                            if (FileRefusal.of(e) != FileRefusal.NotText) failure = words(e)
                        }
                    }
                }
            }
        } finally {
            loading = false
        }
    }

    fun open() {
        scope.launch {
            val file = whole() ?: return@launch
            unopenable = !viewFile(context, file)
        }
    }
    fun share() {
        scope.launch {
            val file = whole() ?: return@launch
            try { context.startActivity(shareIntent(context, listOf(file))) } catch (_: Exception) { }
        }
    }

    Column(Modifier.fillMaxSize().background(Theme.base)) {
        NavBar(
            title = name,
            subtitle = { Text(facts(path, size), color = Theme.secondaryInk, style = mono(11), maxLines = 1, overflow = TextOverflow.Ellipsis) },
            leading = { if (linked) BarBack({ nav.pop() }) else BarWord("Done", { nav.pop() }, color = agentInk) },
            trailing = {
                if (markdown) BarWord(markdownOther(rendered), { rendered = !rendered })
                BarIcon(PixelArt.share, "Share", !tooLarge && downloading == null) { share() }
            },
            narrowTrailing = {
                BarIcon(PixelArt.share, "Share", !tooLarge && downloading == null) { share() }
                if (markdown) BarMore { listOf(PixelBox.Action(markdownOther(rendered)) { rendered = !rendered }) }
            },
        )
        Box(Modifier.weight(1f).fillMaxWidth()) {
            val shown = picture
            val body = text
            when {
                shown != null -> ZoomableImage(shown)
                body != null && markdown && rendered -> MarkdownFileBody(body, path) { to -> nav.push("roomfile:${model.id}:$to") { RoomFilePage(model, to, linked = true) } }
                body != null -> TextBody(body, truncated)
                loading -> Row(Modifier.fillMaxSize(), horizontalArrangement = Arrangement.Center, verticalAlignment = Alignment.CenterVertically) {
                    BrailleSpinner(color = Theme.secondaryInk)
                    Spacer(Modifier.width(8.dp))
                    Text("Loading", color = Theme.secondaryInk, style = mono(12))
                }
                else -> Column(
                    Modifier.fillMaxSize().padding(Theme.Space.l), horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(Theme.Space.l, Alignment.CenterVertically),
                ) {
                    Box(Modifier.heightIn(min = 54.dp), contentAlignment = Alignment.Center) { FileGlyph(kind, Theme.secondaryInk, side = 54.dp) }
                    Text(facts(path, size), color = Theme.secondaryInk, style = mono(12))
                    val progress = downloading
                    if (tooLarge) {
                        Text(FileRefusal.TooLarge.sentence(mac), color = Theme.secondaryInk, style = plain(13))
                    } else if (progress != null) {
                        Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(6.dp)) {
                            if (classic) ClassicBar(progress, color = Theme.signal, width = 220.dp) else CharMeter(progress, cells = 20)
                            Text("Downloading ${(progress * 100).toInt()}%", color = Theme.secondaryInk, style = mono(11))
                        }
                    } else {
                        SquareButton("Open Preview", { open() }, expand = false)
                    }
                    if (unopenable) {
                        Text("手机上没有能打开此文件的应用。", color = Theme.secondaryInk, style = plain(13))
                        SquareButton("Share", { share() }, expand = false)
                    }
                    failure?.let { Text(it, color = Theme.failed, style = plain(13)) }
                }
            }
        }
        Spacer(Modifier.windowInsetsPadding(WindowInsets.navigationBars))
    }
}

/** A text file a line to a row, long lines wrapped; numbered in the pixel look (as the Files pages show one). */
@Composable
private fun TextBody(text: String, truncated: Boolean) {
    val classic = LocalLook.current.isClassic
    val lines = remember(text) { text.removeSuffix("\n").split("\n") }
    val digits = lines.size.toString().length
    val style = code(12).copy(fontSize = 11.5.sp)
    SelectionContainer {
        LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(Theme.Space.m)) {
            itemsIndexed(lines) { i, line ->
                Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                    if (!classic) Text((i + 1).toString().padStart(digits, ' '), color = Theme.inkDim, style = style, softWrap = false)
                    Text(line.ifEmpty { " " }, Modifier.weight(1f), color = Theme.ink, style = style)
                }
            }
            if (truncated) item { Text("仅显示文件的开头。", Modifier.padding(top = Theme.Space.m), color = Theme.secondaryInk, style = plain(13)) }
        }
    }
}

// MARK: - pictures and files for the next message

/**
 * `+` beside a room's box, as the terminal's simple view has it (user #924): Camera, Photos, Files of this phone, Files
 * on Mac, Paste Image — the same launchers and readers as the terminal's (TerminalPage). This phone's go into the room's
 * shared folder when the message goes; the Mac's go by their own paths. `start`: where Files on Mac opens (the folder
 * the first member seated works in; null: where the Mac starts this phone). Each pick is counted on the box's draft as
 * being read from the moment it is given until it is in the box: nothing goes meanwhile (RoomDraft.reading, #3135).
 */
@Composable
fun RoomPlusButton(model: RoomWriting, start: String?) {
    val context = LocalContext.current
    val classic = LocalLook.current.isClassic
    val nav = LocalNav.current
    val scope = rememberCoroutineScope()
    var anchor by remember { mutableStateOf<androidx.compose.ui.geometry.Rect?>(null) }
    var bounds by remember { mutableStateOf(androidx.compose.ui.geometry.Rect.Zero) }

    /** Files of this phone: a picture made ready (ImagePrep) under a name of its own, any other file as it is. */
    suspend fun take(files: List<UploadFile>, stem: String, said: String? = null) {
        val stamp = LocalDateTime.now().format(DateTimeFormatter.ofPattern("yyyyMMdd-HHmmss"))
        var pictures = 0
        val read = withContext(Dispatchers.IO) {
            files.mapNotNull { f ->
                // The room's shared folder takes up to 25 MB a file (the service's MAX_PUT).
                if (!ImagePrep.isImage(f)) return@mapNotNull (f.name to f.data).takeIf { f.data.size <= 25 * 1024 * 1024 }
                val ready = ImagePrep.prepare(f) ?: return@mapNotNull null
                val ext = ready.name.substringAfterLast('.', "jpg")
                pictures += 1
                "$stem-$stamp${if (pictures == 1) "" else "-$pictures"}.$ext" to ready.data
            }
        }
        model.error = null
        model.writing.attach(read) { data -> ImagePrep.decode(data, 168) }
        if (read.size < files.size) model.error = "有 ${files.size - read.size} 个文件无法读取或超过 25 MB，没有添加。"
        if (said != null) model.error = said
    }

    /** One pick, counted as being read from now (started at once, before any reading) until it is in the box. */
    fun batch(work: suspend () -> Unit) {
        scope.launch(start = CoroutineStart.UNDISPATCHED) { model.writing.whileReading { work() } }
    }

    val takePicture = rememberLauncherForActivityResult(ActivityResultContracts.TakePicturePreview()) { bitmap: Bitmap? ->
        if (bitmap == null) return@rememberLauncherForActivityResult
        batch {
            val out = java.io.ByteArrayOutputStream()
            if (bitmap.compress(Bitmap.CompressFormat.JPEG, 92, out)) take(listOf(UploadFile("photo.jpg", "image/jpeg", out.toByteArray())), "photo")
        }
    }
    val askCamera = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        if (granted) takePicture.launch(null) else model.error = "没有相机权限，无法拍照。"
    }
    val pickPhotos = rememberLauncherForActivityResult(ActivityResultContracts.PickMultipleVisualMedia(RoomFilePath.maxPerMessage)) { uris ->
        if (uris.isEmpty()) return@rememberLauncherForActivityResult
        batch {
            val read = withContext(Dispatchers.IO) { uris.mapIndexedNotNull { i, uri -> readPicture(context, uri, "photo-${i + 1}") } }
            take(read, "photo", if (read.size < uris.size) "有 ${uris.size - read.size} 张图片无法读取，没有添加。" else null)
        }
    }
    val pickFiles = rememberLauncherForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { uris ->
        if (uris.isEmpty()) return@rememberLauncherForActivityResult
        batch {
            val (files, skipped) = withContext(Dispatchers.IO) { readFiles(context, uris) }
            take(files, "photo", if (skipped.isNotEmpty()) "未添加：${skipped.joinToString("、")}（超过 50 MB 或无法读取）" else null)
        }
    }
    fun capture() {
        if (context.checkSelfPermission(android.Manifest.permission.CAMERA) == android.content.pm.PackageManager.PERMISSION_GRANTED) takePicture.launch(null)
        else askCamera.launch(android.Manifest.permission.CAMERA)
    }
    fun macFiles() = nav.present("roomfilesmac:${model.roomId}") {
        MacFilesSheet(terminal = model.roomId, start = start, onPick = { picks -> nav.dismiss("roomfilesmac:${model.roomId}"); model.writing.attachMac(picks) }, onClose = { nav.dismiss("roomfilesmac:${model.roomId}") })
    }
    fun paste() = batch {
        val pasted = pastedImages(context)
        if (pasted.files.isNotEmpty()) take(pasted.files, "pasted", pasted.said) else model.error = pasted.said
    }

    PixelBoxEffect(anchor, { anchor = null }) { at ->
        val rows = ArrayList<PixelBox.Action>()
        if (context.packageManager.hasSystemFeature(android.content.pm.PackageManager.FEATURE_CAMERA_ANY)) rows += PixelBox.Action("Camera", icon = "camera") { capture() }
        rows += PixelBox.Action("Photos", icon = "photo.on.rectangle") { pickPhotos.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageOnly)) }
        rows += PixelBox.Action("Files", icon = "folder") { pickFiles.launch(arrayOf("*/*")) }
        rows += PixelBox.Action("Files on Mac", icon = "laptopcomputer") { macFiles() }
        rows += PixelBox.Action("Paste Image", icon = "doc.on.clipboard") { paste() }
        PixelBox(head = null, cancel = null, actions = rows, anchor = at, width = PixelBox.menuWidth)
    }

    val enabled = model.writing.room > 0
    Box(
        Modifier.size(38.dp).alpha(if (enabled) 1f else 0.4f)
            .onGloballyPositioned { bounds = it.boundsInRoot() }
            .clickable(enabled, role = Role.Button, onClickLabel = "attach") { anchor = bounds }
            .semantics { contentDescription = "attach" },
        contentAlignment = Alignment.Center,
    ) {
        if (classic) Text("+", color = Theme.secondaryInk, style = plain(22))
        else PixelIconView(PixelIcon.plus, tier = PixelIcon.Tier.Inline, color = Theme.secondaryInk)
    }
}

/**
 * The box of a page that writes to a room (the room's, a topic's): the draft's own field ([RoomDraft.input]), so the
 * keyboard offers its pictures ([rememberRoomPaste]); what the user types there is told to the draft, which takes off
 * the file of a token deleted.
 */
@Composable
fun RoomWritingField(
    model: RoomWriting, modifier: Modifier = Modifier, placeholder: String = "", style: TextStyle = plain(16),
    keyboardOptions: KeyboardOptions = KeyboardOptions.Default,
) {
    val writing = model.writing
    LaunchedEffect(writing) { snapshotFlow { writing.input.text.toString() }.collect { writing.typedInto() } }
    PlainField(writing.input, modifier.then(rememberRoomPaste(model)), placeholder = placeholder, style = style, singleLine = false, keyboardOptions = keyboardOptions)
}

/**
 * The room's writer takes a picture the keyboard offers (Gboard's clipboard, a long press's Paste, a screenshot's
 * suggestion) as the terminal's reply box does (`ReplyBox`): one of the message's files, never its text. Read off the
 * main thread, as the Photos button's are. Only a field over a state takes one ([RoomWritingField]).
 */
@OptIn(androidx.compose.foundation.ExperimentalFoundationApi::class)
@Composable
fun rememberRoomPaste(model: RoomWriting): Modifier {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    return Modifier.contentReceiver(object : androidx.compose.foundation.content.ReceiveContentListener {
        override fun onReceive(transferableContent: androidx.compose.foundation.content.TransferableContent): androidx.compose.foundation.content.TransferableContent? {
            if (!transferableContent.hasMediaType(androidx.compose.foundation.content.MediaType.Image)) return transferableContent
            val uris = ArrayList<android.net.Uri>()
            val rest = transferableContent.consume { item: android.content.ClipData.Item -> item.uri?.let { uris.add(it) } != null }
            if (uris.isEmpty()) return rest
            val room = model.writing.room
            if (room <= 0) { model.error = "一条消息最多带 ${RoomFilePath.maxPerMessage} 个文件。"; return rest }
            // Counted as being read from here, before any reading, until it is in the box (#3135).
            scope.launch(start = CoroutineStart.UNDISPATCHED) {
                model.writing.whileReading {
                    val stamp = LocalDateTime.now().format(DateTimeFormatter.ofPattern("yyyyMMdd-HHmmss"))
                    val read = withContext(Dispatchers.IO) {
                        com.agentswitch.android.terminals.givenPictures(context, uris.take(room), othersUnreadable = true) { i ->
                            if (uris.size == 1) "pasted-$stamp" else "pasted-$stamp-${i + 1}"
                        }.files.map { it.name to it.data }
                    }
                    model.error = null
                    model.writing.attach(read) { data -> ImagePrep.decode(data, 168) }
                    val over = (uris.size - room).coerceAtLeast(0)
                    PastedWords.given(unreadable = uris.size - over - read.size, over = over, most = RoomFilePath.maxPerMessage)?.let { model.error = it }
                }
            }
            return rest
        }
    })
}

/** The pictures and files waiting to go with the next message, above the box: each small, with its `×`; and how far they have gone. */
@Composable
fun RoomAttachmentStrip(model: RoomWriting) {
    val items = model.writing.attachments
    val preparing = model.writing.preparing
    if (items.isEmpty() && !preparing) return
    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
        if (items.isNotEmpty()) {
            Row(Modifier.horizontalScroll(rememberScrollState()).padding(end = 8.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                for (item in items) key(item.id) { AttachmentTile(item, removable = true) { model.writing.detach(item.id) } }
            }
        }
        if (preparing) {
            Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
                BrailleSpinner(color = Theme.secondaryInk)
                Text("Preparing", color = Theme.secondaryInk, style = mono(11))
            }
        }
    }
}

private val tileSide: Dp = 56.dp

@Composable
private fun AttachmentTile(item: RoomAttachment, removable: Boolean, remove: () -> Unit) {
    val shape = lookShape(8.dp)
    Box(Modifier.padding(top = 6.dp)) {
        Box(Modifier.size(tileSide).clip(shape).background(Theme.raised).border(1.dp, Theme.line, shape), contentAlignment = Alignment.Center) {
            val thumbnail = item.thumbnail
            if (thumbnail != null) Image(thumbnail.asImageBitmap(), null, Modifier.fillMaxSize(), contentScale = ContentScale.Crop)
            else Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(3.dp)) {
                // A file: its kind and its name.
                FileGlyph(if (item.isFolder) FileKind.Folder else FileKinds.of(item.name), Theme.secondaryInk, side = 22.dp)
                Text(item.name, Modifier.padding(horizontal = 3.dp), color = Theme.secondaryInk, style = mono(9), maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
            }
        }
        if (removable) {
            Box(
                Modifier.align(Alignment.TopEnd).offset(x = 6.dp, y = (-6).dp).size(20.dp).background(Color.Black.copy(alpha = 0.7f), lookShape(10.dp))
                    .clickable(role = Role.Button, onClickLabel = "移除 ${item.name}", onClick = remove)
                    .semantics { contentDescription = "移除 ${item.name}" },
                contentAlignment = Alignment.Center,
            ) {
                if (LocalLook.current.isClassic) Text("×", color = Color.White, style = plain(15, FontWeight.Bold))
                else PixelIconView(PixelIcon.close, tier = PixelIcon.Tier.Micro, color = Color.White)
            }
        }
    }
}
