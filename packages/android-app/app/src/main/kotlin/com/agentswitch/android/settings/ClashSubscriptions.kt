package com.agentswitch.android.settings

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.toggleableState
import androidx.compose.ui.state.ToggleableState
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.agentswitch.android.components.ErrorText
import com.agentswitch.android.design.BarBack
import com.agentswitch.android.design.BarWord
import com.agentswitch.android.design.BrailleSpinner
import com.agentswitch.android.design.FormRow
import com.agentswitch.android.design.FormSection
import com.agentswitch.android.design.NavBar
import com.agentswitch.android.design.PixelBox
import com.agentswitch.android.design.PixelBoxEffect
import com.agentswitch.android.design.PlainField
import com.agentswitch.android.design.SectionLabel
import com.agentswitch.android.design.Theme
import com.agentswitch.android.design.deckPart
import com.agentswitch.android.design.mono
import com.agentswitch.android.design.plain
import com.agentswitch.android.rememberBack
import com.agentswitch.android.terminals.relativeTime
import com.agentswitch.kit.api.ClashText
import com.agentswitch.kit.api.editClashSubscription
import com.agentswitch.kit.api.removeClashSubscription
import com.agentswitch.kit.api.setClashNode
import com.agentswitch.kit.api.updateClashSubscription

// Several subscriptions (docs/clash-v0.md §10; the iPhone's ClashSubscriptionScreen and ClashAllNodesScreen). New text
// in Settings is in English (user #4061).

/** What went wrong with the last call, said on the page it was made from. */
@Composable
private fun ClashError(clash: ClashModel) {
    clash.error?.let { message -> FormSection { FormRow(first = true) { ErrorText(message, { clash.error = null }, Modifier.weight(1f)) } } }
}

/**
 * One subscription: where it comes from, what it holds, when it was fetched and how often it is fetched again; renamed
 * and removed from here.
 */
@Composable
internal fun ClashSubscriptionScreen(clash: ClashModel, id: String) {
    val back = rememberBack()
    val one = clash.view?.subscriptions?.firstOrNull { it.id == id }
    /** The name being typed; null: not renaming. */
    var name by remember { mutableStateOf<TextFieldState?>(null) }
    var confirmRemove by remember { mutableStateOf(false) }

    PixelBoxEffect(confirmRemove, { confirmRemove = false }) {
        PixelBox(
            head = "Remove ${one?.name ?: "This Subscription"}?", tone = PixelBox.Tone.Red,
            message = "Its nodes leave Clash's groups, and the ones chosen for a service are forgotten.",
            actions = listOf(PixelBox.Action("Remove", PixelBox.Action.Role.Destructive) { clash.run { it.removeClashSubscription(id) }; back() }),
        )
    }

    ProxyPage(one?.name ?: "Subscription", "Clash", trailing = { if (clash.fetching) BrailleSpinner(Modifier.padding(end = 12.dp)) }) {
        ClashError(clash)
        if (one == null) {
            FormSection { FormNote("This subscription is no longer on the Mac.", first = true) }
            return@ProxyPage
        }
        FormSection {
            ValueRow("From", one.origin, first = true, maxLines = 3)
            ValueRow("Nodes", "${one.nodes}")
            one.traffic?.let { ValueRow("Traffic", ClashText.traffic(it), maxLines = 4) }
            ValueRow("Updated", relativeTime(one.updatedAt), maxLines = 2)
            one.error?.let { FormNote("The last update failed; the earlier copy is in use: $it", Theme.waiting) }
            for (provider in one.providers) provider.error?.let { FormNote("Node set ${provider.name} could not be fetched: $it", Theme.waiting) }
            AutoUpdateRow(one.hours) { hours -> if (hours != one.hours) clash.run { it.editClashSubscription(id, hours = hours) } }
            FormButton("Update Now", { clash.fetch { it.updateClashSubscription(id) } }, enabled = !clash.fetching && one.fetched)
        }
        FormSection {
            val typed = name
            if (typed == null) FormButton("Rename…", { name = TextFieldState(one.name) }, first = true)
            else FormRow(first = true) {
                val next = typed.text.toString().trim()
                val focus = remember { FocusRequester() }
                LaunchedEffect(Unit) { focus.requestFocus() }
                val save = {
                    if (next.isNotEmpty() && next != one.name) clash.run { it.editClashSubscription(id, name = next) }
                    name = null
                }
                PlainField(
                    typed, Modifier.weight(1f).focusRequester(focus), placeholder = "Name",
                    keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.None, autoCorrectEnabled = false, imeAction = ImeAction.Done),
                    onKeyboardAction = { save() },
                )
                BarWord(if (next.isEmpty() || next == one.name) "Cancel" else "Rename", save)
            }
            FormButton("Remove", { confirmRemove = true }, enabled = !clash.fetching, destructive = true)
        }
    }
}

/**
 * Every node of every subscription: the one each is of, how long it takes to answer, and a mark that leaves it out of
 * everything when it is cleared. One subscription's alone from the row above them. There may be hundreds, so the rows
 * are made as they show.
 */
@Composable
internal fun ClashAllNodesScreen(clash: ClashModel) {
    var query by remember { mutableStateOf("") }
    /** The subscription shown alone; null: all of them. */
    var only by remember { mutableStateOf<String?>(null) }
    val view = clash.view
    val subscriptions = view?.subscriptions ?: emptyList()
    val table = view?.table ?: emptyList()
    val alone = subscriptions.firstOrNull { it.id == only }
    val names = remember(subscriptions) { subscriptions.associate { it.id to it.name } }
    val nodes = remember(table, alone?.id, query) { ClashText.filtered(table, alone?.id, query) }
    // A node can be left out where the groups are AgentSwitch's (with one subscription that takes `Only My Rules`).
    val canLeaveOut = view?.ownRules ?: false
    // Large text: a node's name has the whole row, on as many lines as it takes, and its time goes under it.
    val large = LocalDensity.current.fontScale >= 1.5f

    Column(Modifier.fillMaxSize().background(Theme.base)) {
        NavBar("All Nodes", leading = { BarBack(rememberBack(), "Clash", showWord = !large) }, trailing = {
            if (clash.testingAll) BrailleSpinner(Modifier.padding(horizontal = 12.dp)) else BarWord(if (large) "Test" else "Test All", { clash.testAll() }, enabled = view?.running == true)
        })
        LazyColumn(
            Modifier.fillMaxSize(),
            contentPadding = PaddingValues(start = 16.dp, end = 16.dp, top = 8.dp, bottom = 24.dp + WindowInsets.safeDrawing.asPaddingValues().calculateBottomPadding()),
        ) {
            item {
                SearchField(query, { query = it })
                ClashError(clash)
                if (subscriptions.size > 1) FormSection {
                    MenuRow("Subscription", alone?.name ?: "All", listOf("All" to { only = null }) + subscriptions.map { s -> s.name to { only = s.id } }, first = true)
                }
                if (view != null && !canLeaveOut) FormSection { FormNote("Turn on Only My Rules to switch single nodes off.", first = true) }
                SectionLabel(ClashText.nodeCount(nodes.size, nodes.count { it.off }), Modifier.padding(start = 16.dp, top = 14.dp, bottom = 7.dp))
            }
            itemsIndexed(nodes, key = { _, node -> node.name }) { i, node ->
                Column(Modifier.deckPart(first = i == 0, last = i == nodes.lastIndex, raised = true)) {
                    val delay = ClashText.delay(clash.allDelays, node.name)
                    val said = if (delay == "Timeout") Theme.waiting else Theme.secondaryInk
                    FormRow(
                        Modifier.semantics { role = Role.Checkbox; toggleableState = if (node.off) ToggleableState.Off else ToggleableState.On },
                        first = i == 0, onClick = if (canLeaveOut || node.off) ({ clash.run { it.setClashNode(node.name, off = !node.off) } }) else null,
                    ) {
                        ChoiceMark(!node.off, box = true)
                        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                            Text(node.name, color = if (node.off) Theme.secondaryInk else Theme.ink, style = plain(16), maxLines = if (large) 3 else 1, overflow = TextOverflow.Ellipsis)
                            Text(listOfNotNull(names[node.sub].takeIf { subscriptions.size > 1 }, node.type).joinToString(" · "), color = Theme.secondaryInk, style = mono(11), maxLines = if (large) 2 else 1, overflow = TextOverflow.Ellipsis)
                            if (large && delay.isNotEmpty()) Text(delay, color = said, style = mono(12))
                        }
                        if (!large) Text(delay, color = said, style = mono(12), maxLines = 1)
                    }
                }
            }
            if (nodes.isEmpty()) item { FormSection { FormNote(if (table.isEmpty()) "No nodes." else "No matching nodes.", first = true) } }
        }
    }
}
