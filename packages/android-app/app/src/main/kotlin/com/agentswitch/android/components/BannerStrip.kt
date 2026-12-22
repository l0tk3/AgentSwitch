package com.agentswitch.android.components

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.agentswitch.android.design.DitherShadow
import com.agentswitch.android.design.LocalLook
import com.agentswitch.android.design.Theme
import com.agentswitch.android.design.floatingShadow
import com.agentswitch.android.design.plain
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first

/** How long what the app says in passing stays. */
private const val BANNER_MS = 4_000L

/**
 * What the app says in passing (`AppModel.banner`), over the pages and the sheets and under a box and the lock (iOS
 * `BannerWindow`, lead #3507, #4183): away when tapped or after a few seconds of being seen — not counted under the
 * lock or behind. Only the strip takes a touch, the page under it the rest, and it takes no focus from the keyboard.
 */
@Composable
fun BannerStrip(text: String, modifier: Modifier = Modifier, close: () -> Unit) {
    val closeNow by rememberUpdatedState(close)
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    LaunchedEffect(text) {
        lifecycle.currentStateFlow.first { it.isAtLeast(Lifecycle.State.STARTED) }
        delay(BANNER_MS)
        closeNow()
    }
    val classic = LocalLook.current.isClassic
    val shape = RoundedCornerShape(if (classic) 14.dp else 0.dp)
    Box(modifier.fillMaxWidth().statusBarsPadding().padding(start = 16.dp, end = 20.dp, top = 6.dp), contentAlignment = Alignment.TopCenter) {
        Box(Modifier.widthIn(max = 480.dp).clickable(remember { MutableInteractionSource() }, null, role = Role.Button) { closeNow() }.semantics { liveRegion = LiveRegionMode.Polite }) {
            if (!classic) DitherShadow(Modifier.matchParentSize().offset(4.dp, 4.dp))
            Text(
                text,
                (if (classic) Modifier.floatingShadow(shape).background(Theme.panel, shape).padding(horizontal = 16.dp, vertical = 10.dp)
                else Modifier.background(Theme.base).border(1.dp, Theme.ink).padding(horizontal = 12.dp, vertical = 8.dp)),
                color = Theme.ink, style = plain(13).copy(lineHeight = 18.sp), textAlign = TextAlign.Center, maxLines = 4, overflow = TextOverflow.Ellipsis,
            )
        }
    }
}
