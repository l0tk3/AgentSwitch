package com.agentswitch.android.settings

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import com.agentswitch.android.AppModel
import com.agentswitch.android.LocalAppModel
import com.agentswitch.android.demo.LocalDemo
import com.agentswitch.android.design.BarBack
import com.agentswitch.android.design.BrailleSpinner
import com.agentswitch.android.rememberBack
import com.agentswitch.android.design.FormRow
import com.agentswitch.android.design.FormSection
import com.agentswitch.android.design.LocalLook
import com.agentswitch.android.design.Theme
import com.agentswitch.android.design.mono
import com.agentswitch.android.design.plain
import com.agentswitch.kit.api.RoomSettings
import com.agentswitch.kit.api.roomSettings
import com.agentswitch.kit.api.setRoomSetting

/** Loads the Mac's room settings whenever the connected Mac or its turn changes (or fills demo state). */
@Composable
internal fun LoadMacRooms() {
    val model = LocalAppModel.current
    val holder = model.roomSettings
    val demo = LocalDemo.current
    val screen = com.agentswitch.android.demo.LocalDemoScreen.current
    val mac = model.profile?.fingerprint
    // Read as the page comes and whenever the Mac (or its turn) changes.
    LaunchedEffect(mac, model.session, demo, screen) {
        if (demo && model.api == null) {
            // `roomsettingsoff`: the switches off; `roomsettingsold`: a Mac without Wait for Unsent Text.
            holder.demo(RoomSettings(
                RoomSettings.SafeguardRewind.Stop,
                holdForDraft = when (screen) { "roomsettingsold" -> null; "roomsettingsoff" -> false; else -> true },
                quietMentions = screen == "roomsettings",
            ))
            return@LaunchedEffect
        }
        val api = model.api ?: return@LaunchedEffect
        if (mac != null) holder.load(mac) { api.roomSettings() }
    }
}

/** Settings › This Mac › Rooms on Mac page (Batch 1C). */
@Composable
internal fun RoomsOnMacPage(open: (SettingsRoute) -> Unit) {
    SettingsPage("Rooms on Mac", leading = { BarBack(rememberBack(), "Settings") }) {
        MacRoomsSection(open)
    }
}

/**
 * Settings › Rooms on Mac: the rooms' settings the Mac keeps for all its rooms (the iPhone's `RoomsSettingsSection`;
 * lead #2291, #4153, #5424) — Safeguard Rewind, Wait for Unsent Text, and global Reduce Interruptions default.
 */
@Composable
internal fun MacRoomsSection(open: (SettingsRoute) -> Unit) {
    val model = LocalAppModel.current
    val holder = model.roomSettings
    LoadMacRooms()
    val settings = holder.settings
    if (holder.unsupported || (settings == null && holder.problem == null)) return
    val setting = holder.setting
    val hold = (setting as? RoomSettings.Change.HoldForDraft)?.on ?: settings?.holdForDraft
    val quiet = (setting as? RoomSettings.Change.QuietMentions)?.on ?: settings?.quietMentions ?: false
    FormSection("Rooms on Mac", footer = hold?.let { RoomSettings.holdSays(it) }) {
        NavRow(
            "Safeguard Rewind", first = true, enabled = settings != null, monoValue = false,
            value = ((setting as? RoomSettings.Change.Rewind)?.to ?: settings?.safeguardRewind)?.word,
        ) { open(SettingsRoute.SafeguardRewind) }
        // Only from a Mac that has it (lead #4153).
        if (hold != null) ToggleRow(RoomSettings.holdWord, hold, enabled = setting == null) { on ->
            pick(model, RoomSettings.Change.HoldForDraft(on))
        }
    }
    FormSection(footer = RoomSettings.quietSays(quiet)) {
        ToggleRow(RoomSettings.quietWord, quiet, first = true, enabled = settings != null && setting == null) { on ->
            pick(model, RoomSettings.Change.QuietMentions(on))
        }
        holder.problem?.let { NoteRow(it, color = Theme.failed) }
    }
}

/** One setting set on the Mac shown, as it is now (lead #2326); the demo takes it with no Mac. */
private fun pick(model: AppModel, change: RoomSettings.Change) {
    val holder = model.roomSettings
    val api = model.api
    val mac = model.profile?.fingerprint
    if (api == null || mac == null) {
        val now = holder.settings ?: return
        holder.demo(when (change) {
            is RoomSettings.Change.Rewind -> now.copy(safeguardRewind = change.to)
            is RoomSettings.Change.HoldForDraft -> now.copy(holdForDraft = change.on)
            is RoomSettings.Change.QuietMentions -> now.copy(quietMentions = change.on)
        })
        return
    }
    holder.set(change, mac, write = { api.setRoomSetting(change) }) { model.handle(it, api) }
}

/**
 * The two ways a member Claude's safeguard flagged goes back to before the room's message it was answering, each with
 * what it does (the Mac's words); picking one sets it on the Mac.
 */
@Composable
internal fun SafeguardRewindPage() {
    val model = LocalAppModel.current
    val holder = model.roomSettings
    val classic = LocalLook.current.isClassic
    val setting = (holder.setting as? RoomSettings.Change.Rewind)?.to
    val busy = holder.setting != null
    SettingsPage("Safeguard Rewind", leading = { BarBack(rememberBack(), "Rooms on Mac") }) {
        FormSection {
            RoomSettings.SafeguardRewind.entries.forEachIndexed { i, one ->
                val on = (setting ?: holder.settings?.safeguardRewind) == one
                // One change at a time; nothing to pick before it is read.
                val enabled = !busy && holder.settings != null
                FormRow(Modifier.alpha(if (enabled || setting == one) 1f else 0.4f), first = i == 0, onClick = if (enabled) ({ pick(model, RoomSettings.Change.Rewind(one)) }) else null) {
                    if (!classic) Text(if (on) "<x>" else "< >", Modifier.align(Alignment.Top), color = if (on) Theme.signal else Theme.inkDim, style = mono(14, if (on) FontWeight.SemiBold else FontWeight.Normal))
                    Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                        Text(one.word, color = Theme.ink, style = plain(16))
                        Text(one.says, color = Theme.secondaryInk, style = plain(13))
                    }
                    if (setting == one) BrailleSpinner()
                    else if (on && classic) Text("✓", Modifier.padding(start = 4.dp), color = Theme.signal, style = plain(16, FontWeight.SemiBold))
                }
            }
            holder.problem?.let { NoteRow(it, color = Theme.failed) }
        }
    }
}
