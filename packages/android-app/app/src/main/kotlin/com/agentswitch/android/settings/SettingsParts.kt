package com.agentswitch.android.settings

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.material3.pulltorefresh.PullToRefreshDefaults
import androidx.compose.material3.pulltorefresh.rememberPullToRefreshState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.unit.dp
import com.agentswitch.android.LocalNav
import com.agentswitch.android.design.ChristmasSkySnowOverlay
import com.agentswitch.android.design.FormRow
import com.agentswitch.android.design.LocalLook
import com.agentswitch.android.design.LookSwitch
import com.agentswitch.android.design.NavBar
import com.agentswitch.android.design.PixelIconView
import com.agentswitch.android.design.PixelSegmentedSwitch
import com.agentswitch.android.design.PixelStepper
import com.agentswitch.android.design.Theme
import com.agentswitch.android.design.mono
import com.agentswitch.android.design.plain
import com.agentswitch.android.terminals.LookSymbol
import com.agentswitch.android.terminals.LookSymbolIcon
import com.agentswitch.kit.api.SessionSummary
import com.agentswitch.kit.design.PixelIcon
import kotlinx.coroutines.launch

/** Where Settings can lead: the Mac's details, the Mac's coding sessions and one of them, the pages of its groups, and About's open-source licenses and each one's text. */
sealed class SettingsRoute(val key: String) {
    data object Mac : SettingsRoute("settings/mac")
    data object Sessions : SettingsRoute("settings/sessions")
    data class Session(val summary: SessionSummary) : SettingsRoute("settings/session/${summary.id}")
    data object RoomsOnMac : SettingsRoute("settings/roomsonmac")
    data object MacApp : SettingsRoute("settings/macapp")
    data class PalettePicker(val dark: Boolean) : SettingsRoute("settings/palette/${if (dark) "dark" else "light"}")
    data class CustomPaletteEditor(val dark: Boolean) : SettingsRoute("settings/palette/custom/${if (dark) "dark" else "light"}")
    data object HolidayThemes : SettingsRoute("settings/holidays")
    data object RoomsAndTopics : SettingsRoute("settings/roomsandtopics")
    data object AlertsAndVoice : SettingsRoute("settings/alertsandvoice")
    data object Voice : SettingsRoute("settings/voice")
    data object EdgeTools : SettingsRoute("settings/edgetools")
    data object SafeguardRewind : SettingsRoute("settings/safeguardrewind")
    data object Storage : SettingsRoute("settings/storage")

    /** One room's files, in the Mac's turn its row was read in. */
    data class StorageRoom(val room: com.agentswitch.kit.api.StorageReport.Room, val ticket: Int) : SettingsRoute("settings/storage/${room.id}")
    data object About : SettingsRoute("settings/about")
    data object Licenses : SettingsRoute("settings/licenses")
    data class LicenseText(val text: String) : SettingsRoute("settings/license/$text")
}

/** A page of Settings (or its tab): the bar, then grouped rows; `onRefresh` makes it a pull to refresh. */
@Composable
internal fun SettingsPage(
    title: String,
    modifier: Modifier = Modifier,
    tab: Boolean = false,
    onRefresh: (suspend () -> Unit)? = null,
    subtitle: (@Composable () -> Unit)? = null,
    leading: @Composable RowScope.() -> Unit = {},
    trailing: @Composable RowScope.() -> Unit = {},
    scroll: androidx.compose.foundation.ScrollState = rememberScrollState(),
    content: @Composable ColumnScope.() -> Unit,
) {
    val body: @Composable () -> Unit = {
        // A tab sits above the tab bar, which has taken the bottom inset; a page over the tabs has not.
        val insets = if (tab) WindowInsets.safeDrawing.only(WindowInsetsSides.Horizontal) else WindowInsets.safeDrawing.only(WindowInsetsSides.Horizontal + WindowInsetsSides.Bottom)
        Column(
            Modifier.fillMaxSize().verticalScroll(scroll).windowInsetsPadding(insets).padding(start = 16.dp, end = 16.dp, top = 8.dp, bottom = 24.dp),
            content = content,
        )
    }
    Column(modifier.fillMaxSize().background(Theme.base)) {
        NavBar(title, subtitle = subtitle, leading = leading, trailing = trailing, holidayBadge = tab)
        Box(Modifier.weight(1f).fillMaxWidth()) {
            if (onRefresh == null) body() else {
                val scope = rememberCoroutineScope()
                var refreshing by remember { mutableStateOf(false) }
                val state = rememberPullToRefreshState()
                PullToRefreshBox(
                    isRefreshing = refreshing,
                    onRefresh = { scope.launch { refreshing = true; try { onRefresh() } finally { refreshing = false } } },
                    modifier = Modifier.fillMaxSize(),
                    state = state,
                    indicator = { PullToRefreshDefaults.Indicator(state, refreshing, Modifier.align(Alignment.TopCenter), containerColor = Theme.raised, color = Theme.signal) },
                ) { body() }
            }
            if (Theme.isChristmas) ChristmasSkySnowOverlay(Modifier.align(Alignment.TopCenter))
        }
    }
}

/** A row that leads to a page: its word, what it says now, and the chevron. Dim and still when `enabled` is false. */
@Composable
internal fun NavRow(
    label: String,
    first: Boolean = false,
    value: String? = null,
    enabled: Boolean = true,
    monoValue: Boolean = true,
    valueColor: androidx.compose.ui.graphics.Color = Theme.secondaryInk,
    onClick: () -> Unit,
) {
    FormRow(Modifier.alpha(if (enabled) 1f else 0.4f), first = first, onClick = if (enabled) onClick else null) {
        Text(label, color = Theme.ink, style = plain(16), maxLines = 1)
        Spacer(Modifier.weight(1f))
        if (value != null) Text(value, color = valueColor, style = if (monoValue) mono(13) else plain(16), maxLines = 1)
        Chevron()
    }
}

/** What a row that leads to a page ends with. */
@Composable
internal fun Chevron() {
    if (LocalLook.current.isClassic) LookSymbolIcon(LookSymbol.ChevronRight, side = 13.dp, color = Theme.inkDim, bold = true)
    else PixelIconView(PixelIcon.chevronRight, tier = PixelIcon.Tier.Micro, color = Theme.inkDim)
}

/** A row with a switch: one single toggleable accessibility node carrying label and state; right switch is visual only. */
@Composable
internal fun ToggleRow(label: String, checked: Boolean, first: Boolean = false, enabled: Boolean = true, onChange: (Boolean) -> Unit) {
    val classic = LocalLook.current.isClassic
    FormRow(
        Modifier
            .alpha(if (enabled) 1f else 0.4f)
            .toggleable(value = checked, enabled = enabled, role = Role.Switch, onValueChange = onChange),
        first = first,
    ) {
        Text(label, Modifier.weight(1f), color = Theme.ink, style = if (classic) plain(16) else mono(14))
        LookSwitch(checked = checked, onCheckedChange = null, enabled = enabled, decorative = true)
    }
}

/** A row of one button-like word (`Add Mac`, `Choose Route Again`). */
@Composable
internal fun ActionRow(label: String, first: Boolean = false, enabled: Boolean = true, color: androidx.compose.ui.graphics.Color = Theme.ink, onClick: () -> Unit) {
    FormRow(Modifier.alpha(if (enabled) 1f else 0.4f), first = first, onClick = if (enabled) onClick else null) {
        Text(label, color = color, style = plain(16))
    }
}

/** A sentence in a group (a footnote line). */
@Composable
internal fun NoteRow(text: String, first: Boolean = false, color: androidx.compose.ui.graphics.Color = Theme.secondaryInk) {
    FormRow(first = first) { Text(text, Modifier.weight(1f), color = color, style = plain(13)) }
}

/** Segmented control: rounded in Classic, sharp equal-width PixelSegmentedSwitch in Pixel mode. */
@Composable
internal fun Segmented(labels: List<String>, selected: Int, onSelect: (Int) -> Unit, modifier: Modifier = Modifier) {
    if (labels.isEmpty()) return
    if (!LocalLook.current.isClassic) {
        PixelSegmentedSwitch(labels, selected, onSelect, modifier)
        return
    }
    val pill = if (Theme.isDark) Theme.raised else Theme.panel
    val measurer = rememberTextMeasurer()
    val density = LocalDensity.current
    BoxWithConstraints(modifier.fillMaxWidth()) {
        val availablePx = with(density) { (maxWidth - 4.dp).toPx() }.coerceAtLeast(1f)
        val padPx = with(density) { (if (labels.size >= 4) 10.dp else 12.dp).toPx() }
        val candidates = if (labels.size >= 4) listOf(14, 13, 12) else listOf(15, 14, 13)
        // Pick the largest crisp font size that fits equally, or else proportionally, before falling back to scroll.
        var chosenSize = candidates.last()
        var fitsEqual = false
        var fitsProportional = false
        var naturalWidths = labels.map { 1f }
        for (size in candidates) {
            val style = plain(size, FontWeight.SemiBold)
            val widths = labels.map { measurer.measure(it, style = style, maxLines = 1, softWrap = false).size.width.toFloat() }
            if ((widths.max() + padPx) * labels.size <= availablePx) {
                chosenSize = size
                fitsEqual = true
                naturalWidths = widths.map { it + padPx }
                break
            }
            val natural = widths.map { it + padPx }
            if (natural.sum() <= availablePx && !fitsProportional) {
                chosenSize = size
                fitsProportional = true
                naturalWidths = natural
            }
        }
        val activeStyle = plain(chosenSize, FontWeight.SemiBold)
        val normalStyle = plain(chosenSize, FontWeight.Normal)
        if (fitsEqual || fitsProportional) {
            Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(9.dp)).background(Theme.base).padding(2.dp)) {
                for ((i, label) in labels.withIndex()) {
                    val segWeight = if (fitsEqual) 1f else naturalWidths[i].coerceAtLeast(1f)
                    Box(
                        Modifier.weight(segWeight).height(32.dp).clip(RoundedCornerShape(7.dp))
                            .background(if (i == selected) pill else androidx.compose.ui.graphics.Color.Transparent)
                            .clickable(role = Role.RadioButton) { onSelect(i) }
                            .padding(horizontal = 4.dp),
                        contentAlignment = Alignment.Center,
                    ) {
                        Text(label, color = Theme.ink, style = if (i == selected) activeStyle else normalStyle, maxLines = 1, softWrap = false)
                    }
                }
            }
        } else {
            Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(9.dp)).background(Theme.base).horizontalScroll(rememberScrollState()).padding(2.dp)) {
                for ((i, label) in labels.withIndex()) {
                    Box(
                        Modifier.height(32.dp).clip(RoundedCornerShape(7.dp))
                            .background(if (i == selected) pill else androidx.compose.ui.graphics.Color.Transparent)
                            .clickable(role = Role.RadioButton) { onSelect(i) }
                            .padding(horizontal = 10.dp),
                        contentAlignment = Alignment.Center,
                    ) {
                        Text(label, color = Theme.ink, style = if (i == selected) activeStyle else normalStyle, maxLines = 1, softWrap = false)
                    }
                }
            }
        }
    }
}

/** `− | +` stepper: rounded pill in Classic, crisp square PixelStepper in Pixel mode. */
@Composable
internal fun Stepper(onMinus: () -> Unit, onPlus: () -> Unit, canMinus: Boolean, canPlus: Boolean) {
    if (!LocalLook.current.isClassic) {
        PixelStepper(onMinus, onPlus, canMinus, canPlus)
        return
    }
    Row(Modifier.clip(RoundedCornerShape(8.dp)).background(Theme.base).height(32.dp), verticalAlignment = Alignment.CenterVertically) {
        Box(Modifier.width(46.dp).fillMaxSize().clickable(canMinus, role = Role.Button, onClickLabel = "Smaller", onClick = onMinus), contentAlignment = Alignment.Center) {
            Text("−", color = if (canMinus) Theme.ink else Theme.inkDim, style = plain(20))
        }
        Box(Modifier.width(1.dp).height(16.dp).background(Theme.line))
        Box(Modifier.width(46.dp).fillMaxSize().clickable(canPlus, role = Role.Button, onClickLabel = "Larger", onClick = onPlus), contentAlignment = Alignment.Center) {
            Text("+", color = if (canPlus) Theme.ink else Theme.inkDim, style = plain(20))
        }
    }
}

/** Pushes a page of Settings over the tabs. */
@Composable
internal fun rememberOpen(): (SettingsRoute) -> Unit {
    val nav = LocalNav.current
    return { route -> nav.push(route.key) { RouteContent(route) } }
}

/**
 * A page of what one Mac holds: another Mac chosen, it begins anew, so that nothing read from the first, typed for it or
 * still on its way from it is seen on the page of the other (review #4405).
 */
@Composable
internal fun OfOneMac(page: @Composable () -> Unit) = androidx.compose.runtime.key(com.agentswitch.android.LocalAppModel.current.api) { page() }

@Composable
internal fun RouteContent(route: SettingsRoute) {
    val model = com.agentswitch.android.LocalAppModel.current
    when (route) {
        SettingsRoute.Mac -> model.profile?.let { MacDetailsView(it) }
        SettingsRoute.Sessions -> OfOneMac { SessionsView() }
        is SettingsRoute.Session -> com.agentswitch.android.terminals.SessionTranscriptView(route.summary)
        SettingsRoute.RoomsOnMac -> OfOneMac { RoomsOnMacPage(rememberOpen()) }
        SettingsRoute.MacApp -> OfOneMac { MacAppPage() }
        is SettingsRoute.PalettePicker -> PalettePickerPage(route.dark, rememberOpen())
        is SettingsRoute.CustomPaletteEditor -> CustomPaletteEditorPage(route.dark)
        SettingsRoute.HolidayThemes -> HolidayThemesPage()
        SettingsRoute.RoomsAndTopics -> RoomsAndTopicsPage()
        SettingsRoute.AlertsAndVoice -> AlertsAndVoicePage(rememberOpen())
        SettingsRoute.Voice -> SpeechVoiceView()
        SettingsRoute.EdgeTools -> com.agentswitch.android.edge.EdgeSettingsPage(
            onOpenApproval = { job -> model.edge.activeApproval = job },
            onOpenRemoteLocalApproval = { item -> model.edge.openRemoteLocalApproval(item) },
        )
        SettingsRoute.SafeguardRewind -> SafeguardRewindPage()
        SettingsRoute.Storage -> StoragePage()
        is SettingsRoute.StorageRoom -> RoomStoragePage(route.room, route.ticket)
        SettingsRoute.About -> AboutPage(rememberOpen())
        SettingsRoute.Licenses -> OpenSourceLicensesView()
        is SettingsRoute.LicenseText -> LicenseTextView(route.text)
    }
}
