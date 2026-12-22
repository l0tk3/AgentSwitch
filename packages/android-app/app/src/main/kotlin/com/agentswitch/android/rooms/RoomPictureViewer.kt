package com.agentswitch.android.rooms

import android.graphics.Bitmap
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.pager.HorizontalPager
import androidx.compose.foundation.pager.rememberPagerState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.RectangleShape
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.material3.Text
import com.agentswitch.android.LocalAppModel
import com.agentswitch.android.LocalNav
import com.agentswitch.android.Nav
import com.agentswitch.android.design.BrailleSpinner
import com.agentswitch.android.design.ClassicIcon
import com.agentswitch.android.design.ClassicIconKind
import com.agentswitch.android.design.LocalLook
import com.agentswitch.android.design.PixelIconView
import com.agentswitch.android.design.PixelSprite
import com.agentswitch.android.design.mono
import com.agentswitch.android.design.plain
import com.agentswitch.android.files.shareIntent
import com.agentswitch.android.platform.ImagePrep
import com.agentswitch.android.terminals.DarkBarsEffect
import com.agentswitch.android.terminals.ZoomableImage
import com.agentswitch.kit.api.RoomClear
import com.agentswitch.kit.api.RoomFilePath
import com.agentswitch.kit.api.RoomPictureSet
import com.agentswitch.kit.design.PixelArt
import com.agentswitch.kit.design.PixelIcon
import com.agentswitch.android.files.Downloads
import com.agentswitch.android.files.rememberDownloads
import java.io.File
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** Opens the pictures of a room or a topic, large, over the page. */
fun Nav.openRoomPictures(model: RoomPageModel, set: RoomPictureSet) = present("roompictures:${model.id}") { RoomPictureViewer(model, set) }

/**
 * A room's pictures large, over everything (gap 3.7, user #813; the iPhone's `RoomPictureViewer`): swiped left and right
 * to the one sent before and after; `3 / 7`, who sent it and when at the top, hidden by a tap. Pinched or tapped twice
 * it is zoomed, a drag then moves about it, and pages turn again once it is back at its size. `Share` gives the one on
 * show to the system's share sheet.
 */
@Composable
private fun RoomPictureViewer(model: RoomPageModel, set: RoomPictureSet) {
    val nav = LocalNav.current
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val classic = LocalLook.current.isClassic
    val state = rememberPagerState(set.start) { set.items.size }
    var zoomed by remember { mutableStateOf(false) }
    /** The bar at the top is hidden. */
    var bare by remember { mutableStateOf(false) }
    /** Those fetched since it was opened, by where each is on the Mac. */
    val copies = remember { mutableStateMapOf<String, File>() }
    val downloads = rememberDownloads("room")
    DarkBarsEffect()
    // Its messages were cleared (user #4555), here or on another device: closed with them.
    LaunchedEffect(model.clearedUpTo) { if (set.items.any { RoomClear.gone(it.seq, model.clearedUpTo) }) nav.dismiss("roompictures:${model.id}") }

    Box(Modifier.fillMaxSize().background(Color.Black)) {
        HorizontalPager(state, Modifier.fillMaxSize(), userScrollEnabled = !zoomed, key = { set.items[it].path }) { i ->
            val path = set.items[i].path
            PicturePage(model, path, copies, downloads, onZoomed = { if (i == state.currentPage) zoomed = it }, onTap = { bare = !bare })
        }
        if (!bare) {
            val item = set.items[state.currentPage]
            val copy = copies[item.path]
            Box(
                Modifier.fillMaxWidth().background(Brush.verticalGradient(listOf(Color.Black.copy(alpha = 0.6f), Color.Transparent)))
                    .statusBarsPadding().padding(start = 14.dp, end = 14.dp, top = 6.dp, bottom = 12.dp),
            ) {
                RoundButton("Close", classic, Modifier.align(Alignment.CenterStart), onClick = { nav.pop() }) {
                    if (classic) ClassicIcon(ClassicIconKind.Symbol("xmark"), 14.dp, 14.dp, Color.White)
                    else PixelIconView(PixelIcon.close, tier = PixelIcon.Tier.Bar, color = Color.White)
                }
                Column(Modifier.align(Alignment.Center).padding(horizontal = 52.dp), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(2.dp)) {
                    Text(
                        "${state.currentPage + 1} / ${set.items.size}",
                        Modifier.semantics { contentDescription = "第 ${state.currentPage + 1} 张，共 ${set.items.size} 张" },
                        color = Color.White, style = if (classic) plain(16, FontWeight.SemiBold) else mono(16, FontWeight.SemiBold), maxLines = 1,
                    )
                    Text(
                        "${RoomWords.who(item.from)} · ${RoomWords.time(item.at)}",
                        color = Color.White.copy(alpha = 0.7f), style = if (classic) plain(12) else mono(12), maxLines = 1, overflow = TextOverflow.Ellipsis,
                    )
                }
                RoundButton("Share", classic, Modifier.align(Alignment.CenterEnd), enabled = copy != null, onClick = {
                    if (copy != null) scope.launch { try { context.startActivity(shareIntent(context, listOf(copy))) } catch (_: Exception) { } }
                }) {
                    if (classic) PixelSprite(PixelArt.share, pixel = 2.dp, color = Color.White)
                    else PixelIconView(PixelIcon.share, tier = PixelIcon.Tier.Bar, color = Color.White)
                }
            }
        }
    }
}

@Composable
private fun RoundButton(label: String, classic: Boolean, modifier: Modifier, enabled: Boolean = true, onClick: () -> Unit, glyph: @Composable () -> Unit) {
    Box(
        modifier.size(40.dp).alpha(if (enabled) 1f else 0.4f).clip(if (classic) CircleShape else RectangleShape).background(Color.White.copy(alpha = 0.16f))
            .clickable(enabled, role = Role.Button, onClickLabel = label, onClick = onClick).semantics { contentDescription = label },
        contentAlignment = Alignment.Center,
    ) { glyph() }
}

/** One picture: small, as the timeline has it, at once; then whole as it comes. */
@Composable
private fun PicturePage(model: RoomPageModel, path: String, copies: MutableMap<String, File>, downloads: Downloads, onZoomed: (Boolean) -> Unit, onTap: () -> Unit) {
    val app = LocalAppModel.current
    val context = LocalContext.current
    var bitmap by remember { mutableStateOf<Bitmap?>(RoomPictures.get(model.id, path)) }
    var loading by remember { mutableStateOf(true) }
    var problem by remember { mutableStateOf<String?>(null) }
    LaunchedEffect(path) {
        try {
            val file = copies[path] ?: downloads.take(RoomFilePath.name(path)) { model.fetchWhole(app, path, it) { } }.also { copies[path] = it }
            val whole = withContext(Dispatchers.IO) { ImagePrep.decode(file.readBytes(), 2048) }
            if (whole != null) bitmap = whole else problem = "这张图片打不开。".takeIf { bitmap == null }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            // What was drawn small stays; with nothing, why.
            if (bitmap == null) problem = fileWords(e, app.profile?.name ?: "Mac")
        } finally {
            loading = false
        }
    }
    Box(Modifier.fillMaxSize().semantics { contentDescription = RoomFilePath.name(path) }, contentAlignment = Alignment.Center) {
        // With none yet, too, a tap hides the bar and shows it.
        ZoomableImage(bitmap, onZoomed, onTap)
        problem?.let { Text(it, Modifier.padding(horizontal = 40.dp), color = Color.White.copy(alpha = 0.8f), style = plain(14), textAlign = TextAlign.Center) }
        if (loading) BrailleSpinner(if (bitmap == null) Modifier else Modifier.align(Alignment.BottomCenter).navigationBarsPadding().padding(bottom = 40.dp), color = Color.White)
    }
}
