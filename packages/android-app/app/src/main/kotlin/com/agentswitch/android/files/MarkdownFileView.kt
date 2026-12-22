package com.agentswitch.android.files

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.layout.boundsInRoot
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.agentswitch.android.LocalAppModel
import com.agentswitch.android.components.LocalMarkdownFileLinks
import com.agentswitch.android.components.LocalOpenLink
import com.agentswitch.android.components.MarkdownBlockView
import com.agentswitch.android.design.BrailleSpinner
import com.agentswitch.android.design.PixelBox
import com.agentswitch.android.design.PixelBoxEffect
import com.agentswitch.android.design.Theme
import com.agentswitch.kit.feed.Markdown
import com.agentswitch.kit.feed.MarkdownBlock
import com.agentswitch.kit.feed.MarkdownFile
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/** The bar's word for a Markdown file: the way it is not shown now, a tap away. */
fun markdownOther(rendered: Boolean): String = if (rendered) "Source" else "Rendered"

/**
 * A Markdown file rendered (user #1764, lead #4183; the Files pages' preview, a room's file): its blocks as anywhere, a
 * web link opened as any other; one to another Markdown file within its folder, `open` with that one's path; one
 * to a part of this same file opens nothing; any other file's is told why not (lead #1809). Pictures are not drawn, their words show. A row to a block: a long one is laid
 * out as it is scrolled to, and read apart from the screen.
 */
@Composable
fun MarkdownFileBody(text: String, path: String, open: (String) -> Unit) {
    val app = LocalAppModel.current
    val web = LocalOpenLink.current
    val read by produceState<List<MarkdownBlock>?>(null, text) { value = withContext(Dispatchers.Default) { Markdown.readableBlocks(text) } }
    val blocks = read
    if (blocks == null) {
        Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) { BrailleSpinner(color = Theme.secondaryInk) }
        return
    }
    CompositionLocalProvider(
        LocalMarkdownFileLinks provides true,
        LocalOpenLink provides { link ->
            if (Markdown.isWebLink(link)) web(link)
            else MarkdownFile.target(link, path)?.let { if (it != path) open(it) } ?: run { app.banner = MarkdownFile.onlyBeside }
        },
    ) {
        SelectionContainer {
            LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(Theme.Space.m), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                items(blocks) { MarkdownBlockView(it) }
            }
        }
    }
}

/** A bar's `⋯` and its menu; `actions` asked for as it opens. */
@Composable
fun BarMore(actions: () -> List<PixelBox.Action>) {
    var menu by remember { mutableStateOf<PixelBox?>(null) }
    var bounds by remember { mutableStateOf(Rect.Zero) }
    Box(
        Modifier.onGloballyPositioned { bounds = it.boundsInRoot() }.heightIn(min = 44.dp).width(44.dp)
            .clickable(role = Role.Button, onClickLabel = "More") { menu = PixelBox(cancel = null, actions = actions(), anchor = bounds) }
            .semantics { contentDescription = "More" },
        contentAlignment = Alignment.Center,
    ) { MoreGlyph(Theme.ink) }
    PixelBoxEffect(menu, { menu = null }) { it }
}
