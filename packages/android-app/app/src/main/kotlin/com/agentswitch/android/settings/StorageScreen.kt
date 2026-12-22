package com.agentswitch.android.settings

import android.content.Context
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.toggleableState
import androidx.compose.ui.state.ToggleableState
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.agentswitch.android.LocalAppModel
import com.agentswitch.android.LocalNav
import com.agentswitch.android.demo.DemoStorage
import com.agentswitch.android.demo.LocalDemo
import com.agentswitch.android.demo.LocalDemoScreen
import com.agentswitch.android.design.BarBack
import com.agentswitch.android.design.BarWord
import com.agentswitch.android.design.BrailleSpinner
import com.agentswitch.android.design.FormRow
import com.agentswitch.android.design.FormSection
import com.agentswitch.android.design.LocalLook
import com.agentswitch.android.design.NavBar
import com.agentswitch.android.design.PixelBox
import com.agentswitch.android.design.PixelBoxEffect
import com.agentswitch.android.design.SectionLabel
import com.agentswitch.android.design.Theme
import com.agentswitch.android.design.deckPart
import com.agentswitch.android.design.mono
import com.agentswitch.android.design.plain
import com.agentswitch.android.rememberBack
import com.agentswitch.android.rooms.RoomPictures
import com.agentswitch.android.terminals.LookSymbol
import com.agentswitch.android.terminals.LookSymbolIcon
import com.agentswitch.kit.api.FileSize
import com.agentswitch.kit.api.RoomFile
import com.agentswitch.kit.api.StorageReport
import com.agentswitch.kit.api.StorageWords
import com.agentswitch.kit.api.clearStorage
import com.agentswitch.kit.api.removeRoomFiles
import com.agentswitch.kit.api.roomFiles
import com.agentswitch.kit.api.storage
import com.agentswitch.kit.storage.PhoneStorage
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

// Settings › Storage (user #1032, #1035; docs/files-v0.md §17; the iPhone's `StorageScreen.swift`): what the Mac keeps —
// each room's shared folder (its files picked and deleted on a page of their own), its caches and what nobody owns any
// more, each cleared or all of a group — and what this phone keeps of the Mac's: files opened, the pages' last copies,
// temporary files. All in English (user #4061). No footer explains a row (docs/design-rules.md §5.2).

/** What a clearing is asked about: places of the Mac's, in the turn their rows are of, or this phone's own. */
private sealed class Ask {
    data class Places(val places: List<StorageReport.Place>, val ticket: Int) : Ask()
    data object Phone : Ask()
}

private suspend fun phoneSizes(context: Context): Map<PhoneStorage.Part, Long> = withContext(Dispatchers.IO) {
    PhoneStorage.Part.entries.associateWith { PhoneStorage.bytes(PhoneStorage.folders(it, context.cacheDir)) }
}

private suspend fun clearPhone(context: Context) {
    withContext(Dispatchers.IO) { PhoneStorage.clear(PhoneStorage.Part.entries.flatMap { PhoneStorage.folders(it, context.cacheDir) }) }
    // The rooms' pictures held small in memory go too: read again as their rows show.
    RoomPictures.forget()
}

@Composable
internal fun StoragePage() {
    val model = LocalAppModel.current
    val holder = model.storage
    val open = rememberOpen()
    val context = LocalContext.current.applicationContext
    val demo = LocalDemo.current && model.api == null
    val screen = LocalDemoScreen.current
    var asking by remember { mutableStateOf<Ask?>(null) }

    suspend fun loadMac() { val api = model.api; if (api == null) holder.show() else holder.load { api.storage() } }

    LaunchedEffect(Unit) { if (!demo) holder.measure { phoneSizes(context) } }
    // Read as the page comes and whenever the Mac (or its turn) changes; nothing of the one before stays.
    LaunchedEffect(model.profile?.fingerprint, model.session, model.api) {
        if (demo) { if (holder.report == null) holder.demo(DemoStorage.report, DemoStorage.phone, DemoStorage.said(screen)); return@LaunchedEffect }
        loadMac()
    }
    // Asked of another Mac's rows: the question goes with them.
    LaunchedEffect(holder.ticket) { (asking as? Ask.Places)?.let { if (it.ticket != holder.ticket) asking = null } }

    fun clear(ask: Ask) {
        if (demo) { DemoStorage.clear(holder, (ask as? Ask.Places)?.places); return }
        when (ask) {
            Ask.Phone -> holder.clearPhone({ clearPhone(context) }) { phoneSizes(context) }
            is Ask.Places -> {
                val api = model.api ?: return
                holder.clear(ask.places, ask.ticket, send = { api.clearStorage(it) }) { api.storage() }
            }
        }
    }

    PixelBoxEffect(asking, { asking = null }) { ask ->
        val (question, word) = when (ask) {
            is Ask.Places -> StorageWords.clearQuestion(ask.places) to StorageWords.clearWord(ask.places)
            Ask.Phone -> StorageWords.Question(
                "Clear Caches on This Phone?",
                "About ${FileSize.short(holder.phone.values.sum())} will be freed. Copies of opened files and pages are deleted and read from the Mac again when needed.",
            ) to "Clear"
        }
        PixelBox(question.title, PixelBox.Tone.Red, question.message, actions = listOf(PixelBox.Action(word, PixelBox.Action.Role.Destructive) { clear(ask) }))
    }

    SettingsPage(
        "Storage", leading = { BarBack(rememberBack(), "Settings") },
        onRefresh = if (demo) null else ({ holder.measure { phoneSizes(context) }; loadMac() }),
    ) {
        if (holder.clearing) FormSection { Busy("Clearing…") }
        holder.said?.let { said ->
            FormSection {
                said.freed?.let { NoteRow(it, first = true, color = Theme.ink) }
                said.problems.forEachIndexed { i, line -> NoteRow(line, first = i == 0 && said.freed == null, color = if (line == StorageHolder.inUse) Theme.secondaryInk else Theme.failed) }
            }
        }
        if (demo || model.profile != null) {
            // The rows and their turn, as drawn: a tap goes with these, whatever the holder has by then (review #4333).
            val rows = holder.rows
            holder.problem?.let { FormSection { NoteRow(it, first = true, color = Theme.failed) } }
            if (rows != null) {
                val report = rows.report
                FormSection("Channels") {
                    report.roomsBySize.forEachIndexed { i, room ->
                        SizeRow(room.name, StorageWords.room(room), first = i == 0) { open(SettingsRoute.StorageRoom(room, rows.ticket)) }
                    }
                    if (report.rooms.isEmpty()) NoteRow("No channels.", first = true)
                }
                val ask = { places: List<StorageReport.Place> -> asking = Ask.Places(places, rows.ticket) }
                Places("Mac Caches", report.caches, holder.clearing, ask)
                Places("Orphaned", report.orphans, holder.clearing, ask)
            } else if (holder.older) FormSection { NoteRow(StorageWords.older, first = true) }
            else if (holder.problem == null) FormSection { Busy("Measuring…") }
        }
        FormSection("This Phone") {
            PhoneStorage.Part.entries.forEachIndexed { i, part ->
                FormRow(first = i == 0) {
                    Text(title(part), Modifier.weight(1f), color = Theme.ink, style = plain(16))
                    val bytes = holder.phone[part]
                    if (bytes == null) BrailleSpinner(color = Theme.secondaryInk) else Text(FileSize.short(bytes), color = Theme.secondaryInk, style = mono(13))
                }
            }
            // Not by the disk alone: the rooms' pictures held in memory count nothing here and go too (review #1116).
            ActionRow("Clear Caches…", enabled = !holder.clearing, color = Theme.failed) { asking = Ask.Phone }
        }
    }
}

private fun title(part: PhoneStorage.Part): String = when (part) {
    PhoneStorage.Part.Files -> "Opened Files"
    PhoneStorage.Part.Pages -> "Offline Pages"
    PhoneStorage.Part.Temporary -> "Temporary Files"
}

@Composable
private fun Busy(words: String) = FormRow(first = true) {
    BrailleSpinner(color = Theme.secondaryInk)
    Text(words, color = Theme.secondaryInk, style = plain(16))
}

/** A room: its name and size side by side, or one under the other where they do not fit. */
@Composable
private fun SizeRow(name: String, size: String, first: Boolean, onClick: () -> Unit) {
    FormRow(first = first, onClick = onClick) {
        FlowRow(Modifier.weight(1f), horizontalArrangement = Arrangement.SpaceBetween, verticalArrangement = Arrangement.spacedBy(4.dp), itemVerticalAlignment = Alignment.CenterVertically) {
            Text(name, Modifier.padding(end = 12.dp), color = Theme.ink, style = plain(16), maxLines = 2, overflow = TextOverflow.Ellipsis)
            Text(size, color = Theme.secondaryInk, style = mono(13))
        }
        Chevron()
    }
}

/** A group of the Mac's places: each with its size and `Clear`, all that can go with `Clear All`. */
@Composable
private fun Places(title: String, places: List<StorageReport.Place>, clearing: Boolean, ask: (List<StorageReport.Place>) -> Unit) {
    if (places.isEmpty()) return
    val clearable = places.filter { it.clearable }
    FormSection(title, action = { BarWord("Clear All", { ask(clearable) }, enabled = !clearing && clearable.isNotEmpty()) }) {
        places.forEachIndexed { i, place ->
            FormRow(first = i == 0) {
                Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    Text(place.name, color = Theme.ink, style = plain(16))
                    Text(FileSize.short(place.bytes), color = Theme.secondaryInk, style = mono(13))
                    place.busyWords?.let { Text(it, color = Theme.waiting, style = plain(13)) }
                }
                BarWord("Clear", { ask(listOf(place)) }, enabled = !clearing && place.clearable)
            }
        }
    }
}

/**
 * A room's shared folder on the Mac: its files, the usual picks made easy — `All Pictures`, `Older Than 30 Days` —
 * several deleted at once, each one's outcome shown. A list of up to 500, so its rows are made as they show.
 */
@Composable
internal fun RoomStoragePage(room: StorageReport.Room, ticket: Int) {
    val model = LocalAppModel.current
    val nav = LocalNav.current
    val demo = LocalDemo.current && model.api == null
    val holder = remember { RoomStorageHolder(model.scope, ticket) { model.session } }
    var asking by remember { mutableStateOf<Set<String>?>(null) }

    LaunchedEffect(model.profile?.fingerprint, model.session, model.api) {
        // Another Mac: nothing picked here stays, the page goes.
        if (!holder.isNow) { asking = null; nav.close(SettingsRoute.StorageRoom(room, ticket).key); return@LaunchedEffect }
        if (demo) { holder.demo(DemoStorage.files, StorageWords.pictures(DemoStorage.files.files)); return@LaunchedEffect }
        model.api?.let { api -> holder.load { api.roomFiles(room.id) } }
    }

    PixelBoxEffect(asking, { asking = null }) { paths ->
        val question = StorageWords.removeQuestion(paths.size, holder.files?.files.orEmpty().filter { it.path in paths }.sumOf { it.size })
        PixelBox(question.title, PixelBox.Tone.Red, question.message, actions = listOf(PixelBox.Action("Delete", PixelBox.Action.Role.Destructive) {
            val api = model.api
            if (demo) holder.demo(DemoStorage.files.copy(files = holder.files?.files.orEmpty().filter { it.path !in paths }), emptySet())
            else if (api != null) holder.remove(paths, send = { api.removeRoomFiles(it, room.id) }, read = { api.roomFiles(room.id, alone = true) }) {
                // The page before shows what is there now.
                model.storage.load { api.storage() }
            }
        }))
    }

    val files = holder.files
    val list = files?.files.orEmpty()
    Column(Modifier.fillMaxSize().background(Theme.base)) {
        NavBar(room.name, leading = { BarBack(rememberBack(), "Storage", showWord = LocalDensity.current.fontScale < 1.5f) }, trailing = {
            BarWord("Delete…", { asking = holder.picked }, enabled = holder.picked.isNotEmpty() && !holder.working, color = Theme.failed)
        })
        LazyColumn(
            Modifier.fillMaxSize().windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Horizontal)),
            contentPadding = PaddingValues(start = 16.dp, end = 16.dp, top = 8.dp, bottom = 24.dp + WindowInsets.safeDrawing.asPaddingValues().calculateBottomPadding()),
        ) {
            item {
                FormSection {
                    val able = files != null && !holder.working
                    ActionRow("All Pictures", first = true, enabled = able) { holder.picked = StorageWords.pictures(list) }
                    ActionRow("Older Than 30 Days", enabled = able) { holder.picked = StorageWords.older(list) }
                }
                if (holder.working) FormSection { Busy("Deleting…") }
                listOfNotNull(holder.refused, holder.problem).forEach { FormSection { NoteRow(it, first = true, color = Theme.failed) } }
                holder.results?.let { results ->
                    FormSection {
                        NoteRow(StorageWords.freed(results.freed), first = true, color = Theme.ink)
                        for (r in results.results) r.errorWords?.let { NoteRow("${r.path}: $it", color = Theme.failed) }
                    }
                }
                SectionLabel(
                    if (holder.picked.isEmpty()) "Files" else "${holder.picked.size} Selected · ${FileSize.short(holder.pickedBytes)}",
                    Modifier.padding(start = 16.dp, top = 14.dp, bottom = 7.dp),
                )
                if (files == null) { if (holder.problem == null) FormSection { Busy("Loading") } }
                else if (list.isEmpty() && !files.more) FormSection { NoteRow("The shared folder is empty.", first = true) }
            }
            itemsIndexed(list, key = { _, file -> file.path }) { i, file ->
                Column(Modifier.deckPart(first = i == 0, last = i == list.lastIndex, raised = true)) {
                    FileRow(file, file.path in holder.picked, first = i == 0, enabled = !holder.working) { holder.toggle(file.path) }
                }
            }
            if (files?.more == true) item {
                Text("Only some files are listed; quick picks apply to this list.", Modifier.padding(start = 16.dp, end = 16.dp, top = 7.dp), color = Theme.secondaryInk, style = plain(13))
            }
        }
    }
}

@Composable
private fun FileRow(file: RoomFile, on: Boolean, first: Boolean, enabled: Boolean, toggle: () -> Unit) {
    val classic = LocalLook.current.isClassic
    val date = remember(file.modifiedAt) { Instant.ofEpochMilli(file.modifiedAt).atZone(ZoneId.systemDefault()).format(DateTimeFormatter.ofLocalizedDate(FormatStyle.MEDIUM).withLocale(java.util.Locale.US)) }
    FormRow(
        Modifier.alpha(if (enabled) 1f else 0.4f).semantics { role = Role.Checkbox; toggleableState = if (on) ToggleableState.On else ToggleableState.Off },
        first = first, onClick = if (enabled) toggle else null,
    ) {
        if (classic) LookSymbolIcon(if (on) LookSymbol.CheckCircleFill else LookSymbol.Circle, side = 20.dp, color = if (on) Theme.signal else Theme.inkDim)
        else Text(if (on) "[x]" else "[ ]", color = if (on) Theme.signal else Theme.inkDim, style = mono(14, if (on) FontWeight.SemiBold else FontWeight.Normal))
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Text(file.path, color = Theme.ink, style = plain(16), maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
            Text("${FileSize.short(file.size)} · $date", color = Theme.secondaryInk, style = mono(12))
        }
    }
}
