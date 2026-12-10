package com.agentswitch.android.terminals

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEvent
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.isShiftPressed
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.type
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.dp
import com.agentswitch.android.design.LocalLook
import com.agentswitch.android.design.Theme
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.PathCompletion
import com.agentswitch.kit.api.folder
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay

// zsh-like folder completion for a folder line (path-completion/brief.md, user #310): the folders of the level being
// typed in, from the Mac's own `GET /files`, as a strip of chips under the line — a tap takes one (`~/Desktop/`) and
// the strip goes on to the next level. A hardware keyboard has the Mac's keys: Tab, ⇧Tab, ↑ ↓, Return, → at the end, Esc.

/** One field's completion: the levels read while it is open (per folder and hidden), what matches, what is picked. */
class FolderCompletion(private val api: AgentSwitchAPI?) {
    private class Level(val names: List<String>, val more: Int)

    private val levels = HashMap<Pair<String, Boolean>, Level>()

    /** The folders matching what is typed, in zsh's order; empty when none (or the Mac said no). */
    var candidates: List<String> by mutableStateOf(emptyList())
        private set
    /** How many more the Mac did not list. */
    var more: Int by mutableStateOf(0)
        private set
    /** What [candidates] were matched against. */
    var split: PathCompletion.Split by mutableStateOf(PathCompletion.split(""))
        private set
    /** The candidate picked with the keys (Tab, ↑ ↓); -1: none. */
    var picked: Int by mutableStateOf(-1)
    /** Esc closed the strip until the text changes. */
    var closed: Boolean by mutableStateOf(false)

    /** Tab going through the candidates one at a time: they stay as they were, the text is the one written here. */
    private var cycling: List<String>? = null
    private var written: String? = null

    /** The text changed by the user (not by a Tab): what was picked or closed is forgotten. */
    fun typed(text: String) {
        if (text == written) return
        written = null
        cycling = null
        picked = -1
        closed = false
    }

    /** The level [typed] is in read (once while the field is open) and matched. */
    suspend fun load(typed: String) {
        if (cycling != null) return
        val s = PathCompletion.split(typed)
        val hidden = PathCompletion.wantsHidden(typed)
        val key = s.folder to hidden
        val level = levels[key] ?: run {
            val api = api ?: return
            val read = try {
                api.folder(s.folder, hidden, null)?.folder?.let { Level(PathCompletion.folders(it), it.more) }
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                null
            }
            // A refusal (Files off, out of scope, no such folder) is no folders, not an error.
            (read ?: Level(emptyList(), 0)).also { levels[key] = it }
        }
        split = s
        candidates = PathCompletion.matches(level.names, s.word)
        more = level.more
    }

    val shown: Boolean get() = !closed && candidates.isNotEmpty()

    /** A folder taken: its name and `/`, the next level listed. */
    fun take(name: String): String = PathCompletion.taken(name, split.head).also { typed(it) }

    /** A hardware key on the field; the text it writes, or null when it is not one of completion's (the field takes it). */
    fun key(event: KeyEvent, text: String, atEnd: Boolean): Result {
        if (event.type != KeyEventType.KeyDown) return Result.Pass
        val list = cycling ?: candidates
        return when (event.key) {
            Key.Tab -> {
                if (list.isEmpty()) return Result.Used
                if (cycling != null || event.isShiftPressed) {
                    val now = cycling ?: list.also { cycling = it }
                    picked = if (event.isShiftPressed) (if (picked <= 0) now.size - 1 else picked - 1) else (picked + 1) % now.size
                    return cycle(now[picked])
                }
                when (val t = PathCompletion.tab(text, list)) {
                    is PathCompletion.Tab.Write -> { typed(t.text); Result.Write(t.text) }
                    PathCompletion.Tab.Cycle -> { cycling = list; picked = 0; cycle(list[0]) }
                    PathCompletion.Tab.None -> Result.Used
                }
            }
            Key.DirectionDown -> if (!shown) Result.Pass else { picked = (picked + 1).coerceAtMost(list.size - 1); Result.Used }
            Key.DirectionUp -> if (!shown || picked < 0) Result.Pass else { picked -= 1; Result.Used }
            Key.Enter, Key.NumPadEnter -> if (shown && picked in list.indices) Result.Write(take(list[picked])) else Result.Pass
            Key.DirectionRight -> if (atEnd && shown && picked in list.indices) Result.Write(take(list[picked])) else Result.Pass
            Key.Escape -> if (shown) { closed = true; Result.Used } else Result.Pass
            else -> Result.Pass
        }
    }

    private fun cycle(name: String): Result {
        val text = PathCompletion.cycled(name, split.head)
        written = text
        return Result.Write(text)
    }

    /** The candidates the strip shows: those Tab goes through while it does. */
    val list: List<String> get() = cycling ?: candidates

    sealed interface Result {
        /** Not completion's: the field takes it. */
        data object Pass : Result
        /** Taken, nothing written. */
        data object Used : Result
        data class Write(val text: String) : Result
    }
}

/** While the field is focused: the level read again ~150 ms after typing stops. */
@Composable
fun FolderCompletionLoader(completion: FolderCompletion, text: String, focused: Boolean) {
    LaunchedEffect(completion, text, focused) {
        if (!focused) return@LaunchedEffect
        delay(150)
        completion.load(text)
    }
}

/** The strip under the folder line: a chip a folder, a tap takes it; `+N` when the Mac listed fewer than there are. */
@Composable
fun FolderCompletionStrip(completion: FolderCompletion, style: TextStyle, take: (String) -> Unit) {
    val classic = LocalLook.current.isClassic
    val list = completion.list
    val word = completion.split.word
    Row(
        Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()).padding(vertical = 4.dp),
        horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically,
    ) {
        list.forEachIndexed { i, name ->
            val on = i == completion.picked
            val shape = RoundedCornerShape(if (classic) 8.dp else 0.dp)
            Row(
                Modifier
                    .background(if (on) Theme.signal.copy(alpha = 0.16f) else Theme.raised, shape)
                    .border(1.dp, if (on) Theme.signal else Theme.line, shape)
                    .clickable(role = Role.Button, onClickLabel = "补全为 $name") { take(name) }
                    .padding(horizontal = 9.dp, vertical = 6.dp),
                horizontalArrangement = Arrangement.spacedBy(5.dp), verticalAlignment = Alignment.CenterVertically,
            ) {
                if (classic) LookSymbolIcon(LookSymbol.Folder, side = 13.dp, color = Theme.secondaryInk)
                // The part that matched in full ink, the rest a step fainter; a hidden folder all fainter.
                val hidden = name.startsWith(".")
                val range = PathCompletion.matchedRange(name, word)
                Text(
                    buildAnnotatedString {
                        val dim = SpanStyle(color = Theme.secondaryInk)
                        val ink = SpanStyle(color = if (hidden) Theme.secondaryInk else Theme.ink)
                        if (range == null) withStyle(if (word.isEmpty() && !hidden) ink else dim) { append(name) }
                        else {
                            withStyle(dim) { append(name.substring(0, range.first)) }
                            withStyle(ink) { append(name.substring(range.first, range.last + 1)) }
                            withStyle(dim) { append(name.substring(range.last + 1)) }
                        }
                        if (!classic) withStyle(SpanStyle(color = Theme.signal)) { append("/") }
                    },
                    style = style, maxLines = 1,
                )
            }
        }
        if (completion.more > 0) Text("+${completion.more}", color = Theme.inkDim, style = style, maxLines = 1)
    }
}
