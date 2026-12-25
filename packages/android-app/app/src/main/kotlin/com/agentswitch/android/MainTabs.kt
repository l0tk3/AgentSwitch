package com.agentswitch.android

import androidx.compose.foundation.layout.Spacer
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.MutableState
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.RectangleShape
import androidx.compose.ui.layout.layout
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.agentswitch.android.browser.BrowserStore
import com.agentswitch.android.design.Fonts
import com.agentswitch.android.design.HairRule
import com.agentswitch.android.browser.BrowserTab
import com.agentswitch.android.files.FilesSheet
import com.agentswitch.android.rooms.RoomsStore
import com.agentswitch.android.rooms.RoomsTab
import com.agentswitch.android.rooms.DispatchDeskTab
import com.agentswitch.android.rooms.rooms
import com.agentswitch.android.design.LocalLook
import com.agentswitch.android.design.ClassicIcon
import com.agentswitch.android.design.ClassicIconKind
import com.agentswitch.android.design.PixelIconView
import com.agentswitch.android.design.Theme
import com.agentswitch.android.design.mono
import com.agentswitch.android.design.plain
import com.agentswitch.android.settings.SettingsTab
import com.agentswitch.android.terminals.TerminalsStore
import com.agentswitch.android.terminals.TerminalsTab
import com.agentswitch.kit.design.PixelIcon
import androidx.lifecycle.repeatOnLifecycle
import kotlinx.coroutines.delay

/**
 * The entries side by side (docs/terminal-v0.md §1, browser-v0 §1, chatroom-v0 §10): `Terminals`, `Dispatch` (the
 * dispatch desk, a Chat Room: rooms/DispatchDesk.kt), `Rooms`, `Browser` and `Settings` — Files is a sheet from the Terminals page's top bar; their icons are the shaded pictures (docs/ui-v0.md §9: tones of the ink, no hue),
 * whole for the tab in use, fainter for the others.
 *
 * No push: while the app is open the Mac is followed from every tab.
 */
@Composable
fun MainTabs() {
    val model = LocalAppModel.current
    // Where the Mac is now, asked again now and then for as long as this connection lasts (the connection itself
    // asked once when it was made).
    LaunchedEffect(model.connection.endpoint) {
        if (model.connection.endpoint == null) return@LaunchedEffect
        while (true) {
            delay(AppModel.addressRefreshIntervalMs)
            model.refreshAddresses()
        }
    }
    // The terminals are followed from every tab while the app is on screen (the badge, the notifications), locked too.
    WhileAppStarted(model.connection.endpoint) {
        while (true) {
            model.refreshTerminals()
            delay(TerminalsStore.pollIntervalMs)
        }
    }
    // The Mac's browser tabs, from every tab: the badge counts the agents waiting for you; more often on the Browser tab,
    // rarely when the Mac has no browser (RootView.swift).
    WhileAppStarted(Pair(model.connection.endpoint, model.tab)) {
        while (true) {
            model.browser.refreshList(model.browserAPI)
            delay(
                if (model.browser.unsupported) BrowserStore.unsupportedIntervalMs
                else if (model.tab == MainTab.Browser) BrowserStore.pollIntervalMs else BrowserStore.backgroundIntervalMs,
            )
        }
    }
    // The Mac's rooms, from every tab: the badge counts what is not seen yet; more often on the Rooms tab and on
    // Dispatch (its desk is one of them), rarely when
    // the Mac has no Chat Room. Sent with the version the list has, so an unchanged one costs nothing. Locked too: what
    // comes meanwhile is told as from behind (AppModel.looking).
    WhileAppStarted(Pair(model.connection.endpoint, model.tab)) {
        while (true) {
            model.rooms.refresh(model.api)
            // 等你处理 kept current, so that what comes once the app is behind is told and what was seen here is not.
            model.refreshRoomAttention()
            // A message for the user in another room, told (user #782).
            model.refreshLive()
            delay(
                if (model.rooms.unsupported) RoomsStore.unsupportedIntervalMs
                else if (model.tab == MainTab.Rooms || model.tab == MainTab.Dispatch) RoomsStore.pollIntervalMs else RoomsStore.backgroundIntervalMs,
            )
        }
    }
    // Files, asked for from the Terminals page's top bar or a row's `Show in Files`: a sheet from the bottom.
    val nav = LocalNav.current
    LaunchedEffect(model.filesShown) {
        if (!model.filesShown) return@LaunchedEffect
        model.filesShown = false
        nav.present("files", stays = true) { FilesSheet { nav.dismiss("files") } }
    }
    val barHidden = remember { mutableStateOf(false) }
    CompositionLocalProvider(LocalTabBarHidden provides barHidden) {
    Column(Modifier.fillMaxSize().background(Theme.base)) {
        Box(Modifier.weight(1f).fillMaxWidth()) {
            // A tab once opened stays as it was left — its scroll, its search, what was typed — while another is
            // shown (the iPhone's tabs do): it is kept in the composition and only not placed.
            val opened = remember { mutableStateListOf<MainTab>() }
            if (model.tab !in opened) opened.add(model.tab)
            for (tab in opened.toList()) {
                key(tab) {
                    KeptTab(shown = tab == model.tab) {
                        when (tab) {
                            MainTab.Terminals -> TerminalsTab()
                            MainTab.Dispatch -> DispatchDeskTab()
                            MainTab.Rooms -> RoomsTab()
                            MainTab.Browser -> BrowserTab()
                            MainTab.Settings -> SettingsTab()
                        }
                    }
                }
            }
        }
        if (!barHidden.value) {
            val dispatchBadge = model.rooms.rooms.firstOrNull { it.desk }?.let { if (it.forYou) maxOf(it.unread, 1) else 0 } ?: 0
            TabBar(
                model.tab,
                badges = mapOf(
                    MainTab.Terminals to model.terminals.waiting,
                    MainTab.Dispatch to dispatchBadge,
                    MainTab.Rooms to model.rooms.unread,
                    MainTab.Browser to model.browser.waiting,
                ),
            ) { model.tab = it }
        }
    }
    }
}

/** Whether the tab that is shown wants the tab bar gone for now; a tab sets it and clears it as it leaves. */
val LocalTabBarHidden = staticCompositionLocalOf<MutableState<Boolean>> { mutableStateOf(false) }

/** `classic`: what the classic look draws in the picture's place, as the iPhone's tab bar does (line icons, the app's
 *  own mark for Dispatch). */
private class TabItem(val tab: MainTab, val word: String, val pixelIcon: PixelIcon, val classic: ClassicIconKind)

private val tabItems = listOf(
    TabItem(MainTab.Terminals, "Terminals", PixelIcon.terminals, ClassicIconKind.Symbol("terminal")),
    TabItem(MainTab.Dispatch, "Dispatch", PixelIcon.dispatch, ClassicIconKind.Lanes),
    TabItem(MainTab.Rooms, "Rooms", PixelIcon.rooms, ClassicIconKind.Symbol("bubble.left")),
    TabItem(MainTab.Browser, "Browser", PixelIcon.browser, ClassicIconKind.Symbol("globe")),
    TabItem(MainTab.Settings, "Settings", PixelIcon.settings, ClassicIconKind.Symbol("gearshape")),
)

/** The bar under the tabs: flat Pixel v2 icons + square badges in Pixel mode, system icons + red disc in Classic. */
@Composable
private fun TabBar(current: MainTab, badges: Map<MainTab, Int>, onSelect: (MainTab) -> Unit) {
    val classic = LocalLook.current.isClassic
    fun words(on: Boolean): TextStyle {
        val weight = if (on) FontWeight.SemiBold else FontWeight.Medium
        return if (classic) plain(11, weight) else TextStyle(fontSize = 10.sp, fontWeight = weight, fontFamily = Fonts.mono)
    }
    val density = LocalDensity.current
    val measurer = rememberTextMeasurer()
    BoxWithConstraints(Modifier.fillMaxWidth().background(Theme.base)) {
    // With large text the words grow as far as the bar has room for, all five alike, and are never cut ("Termi").
    val fit = with(density) {
        val drawn = tabItems.map { measurer.measure(it.word, words(true), maxLines = 1, softWrap = false).size }
        TabWords.fit(drawn.maxOf { it.width }, drawn.maxOf { it.height }, (maxWidth / tabItems.size - 4.dp).toPx(), 24.dp.toPx())
    }
    Column(Modifier.fillMaxWidth()) {
        HairRule()
        Row(Modifier.fillMaxWidth().windowInsetsPadding(WindowInsets.navigationBars).height(58.dp), horizontalArrangement = Arrangement.SpaceEvenly) {
            for (item in tabItems) {
                val on = item.tab == current
                Column(
                    Modifier.weight(1f).fillMaxSize()
                        .clickable(remember { MutableInteractionSource() }, null, role = Role.Tab) { onSelect(item.tab) }
                        .semantics { selected = on },
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.Center,
                ) {
                    Box(Modifier.size(width = 44.dp, height = 28.dp), contentAlignment = Alignment.Center) {
                        if (classic) ClassicIcon(item.classic, 24.dp, 22.dp, if (on) Theme.signal else Theme.secondaryInk)
                        else PixelIconView(item.pixelIcon, tier = PixelIcon.Tier.Nav, color = if (on) Theme.ink else Theme.secondaryInk)
                        val count = badges[item.tab] ?: 0
                        if (count > 0) {
                            if (classic) {
                                Box(
                                    Modifier.align(Alignment.TopEnd).offset(x = 4.dp, y = (-3).dp).size(17.dp).background(Theme.failed, CircleShape),
                                    contentAlignment = Alignment.Center,
                                ) { Text(if (count > 9) "9+" else count.toString(), color = Color.White, style = plain(11, FontWeight.SemiBold).copy(fontSize = with(density) { 11.dp.toSp() })) }
                            } else {
                                Box(
                                    Modifier.align(Alignment.TopEnd).offset(x = 4.dp, y = (-2).dp).size(width = 18.dp, height = 15.dp).background(Theme.failed, RectangleShape),
                                    contentAlignment = Alignment.Center,
                                ) { Text(if (count > 9) "9+" else count.toString(), color = Color.White, style = mono(10, FontWeight.Bold).copy(fontSize = with(density) { 10.dp.toSp() })) }
                            }
                        }
                    }
                    Text(
                        item.word, Modifier.padding(top = 3.dp),
                        color = if (on) (if (classic) Theme.signal else Theme.ink) else Theme.secondaryInk,
                        style = words(on).let { it.copy(fontSize = with(density) { (it.fontSize.toPx() * fit).toSp() }) },
                        maxLines = 1, softWrap = false,
                    )
                }
            }
        }
    }
    }
}

/** How much of their own size the tab bar's words are drawn at. */
internal object TabWords {
    /** 1 while the widest and the tallest have room; else what makes them fit. */
    fun fit(width: Int, height: Int, roomWide: Float, roomHigh: Float): Float =
        if (width <= 0 || height <= 0) 1f else minOf(1f, roomWide / width, roomHigh / height)
}


/**
 * `block` runs while the app is on screen and stops when it is not (and when `key` changes): nothing is asked of the
 * Mac behind the user's back, and the phone's battery is left alone (docs/ui-v0.md §7.4 省电).
 */
@Composable
fun WhileStarted(key: Any?, block: suspend () -> Unit) {
    val lifecycle = androidx.lifecycle.compose.LocalLifecycleOwner.current.lifecycle
    LaunchedEffect(key, lifecycle) {
        lifecycle.repeatOnLifecycle(androidx.lifecycle.Lifecycle.State.STARTED) { block() }
    }
}

/**
 * [WhileStarted] by the app itself, locked or not (platform/AppLock.kt `UnderTheLock`): what the app follows from every
 * page while it is on screen — the notifications go on under the lock, as from behind.
 */
@Composable
fun WhileAppStarted(key: Any?, block: suspend () -> Unit) {
    val lifecycle = (com.agentswitch.android.platform.LocalAppLifecycle.current ?: androidx.lifecycle.compose.LocalLifecycleOwner.current).lifecycle
    LaunchedEffect(key, lifecycle) {
        lifecycle.repeatOnLifecycle(androidx.lifecycle.Lifecycle.State.STARTED) { block() }
    }
}

/** Whether this tab is the currently visible one inside [MainTabs]; hidden kept tabs pause background animations. */
val LocalTabActive = staticCompositionLocalOf { true }

/** A tab's page: measured always, placed (so drawn and touched) only while it is the one shown. */
@Composable
private fun KeptTab(shown: Boolean, content: @Composable () -> Unit) {
    CompositionLocalProvider(LocalTabActive provides shown) {
        Box(
            Modifier.fillMaxSize().layout { measurable, constraints ->
                val placeable = measurable.measure(constraints)
                layout(placeable.width, placeable.height) { if (shown) placeable.place(0, 0) }
            },
        ) { content() }
    }
}
