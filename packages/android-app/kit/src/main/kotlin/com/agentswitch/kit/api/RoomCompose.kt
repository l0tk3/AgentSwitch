package com.agentswitch.kit.api

import com.agentswitch.kit.feed.InlineRun
import com.agentswitch.kit.feed.InlineText
import com.agentswitch.kit.feed.Markdown
import com.agentswitch.kit.feed.ModelName

// The box, the add-sessions search and a message's Markdown, as the Mac does them since 2026-11-23. The iPhone's
// `RoomCompose.swift`, in Kotlin.

/**
 * What stands in the message box for a file it comes with (the Mac's `RoomAttachTokens`): `[Image #1]` for a picture,
 * `[File name.ext]` for anything else, put in the box when the file is picked. Deleting the token takes the file off;
 * taking the file off deletes the token. The tokens go out with the text, so the reader sees where each file belongs.
 * A file is known by a key (its path on the Mac, or the id of a picture picked on the phone).
 */
class RoomAttachTokens {
    /** Key → its token. */
    private val tokens = LinkedHashMap<String, String>()

    /** The tokens the box has shown: one not yet put in is not "deleted". */
    private val shown = HashSet<String>()

    val all: Map<String, String> get() = tokens

    /** A new token for `key` (named `name`, by default the key's last part), unlike any the box has now. */
    fun add(key: String, name: String = key.trimEnd('/').substringAfterLast('/')): String {
        tokens[key]?.let { return it }
        val used = tokens.values.toSet()
        var token: String
        if (isPicture(name)) {
            var n = 1
            do { token = "[Image #$n]"; n++ } while (token in used)
        } else {
            token = "[File $name]"
            var n = 2
            while (token in used) { token = "[File $name #$n]"; n++ }
        }
        tokens[key] = token
        return token
    }

    /** The box now says `draft`: the keys whose token was there and is gone. */
    fun gone(draft: String): List<String> {
        val out = ArrayList<String>()
        for ((key, token) in tokens) {
            if (draft.contains(token)) shown += token else if (token in shown) out += key
        }
        out.forEach { forget(it) }
        return out.sorted()
    }

    /** `key` taken off: its token, to be cut from the box. */
    fun forget(key: String): String? {
        val token = tokens.remove(key) ?: return null
        shown.remove(token)
        return token
    }

    fun clear() { tokens.clear(); shown.clear() }

    companion object {
        val pictureKinds = setOf("png", "jpg", "jpeg", "gif", "heic", "webp", "tiff", "bmp")

        fun isPicture(name: String): Boolean {
            val last = name.substringAfterLast('/')
            return last.contains('.') && last.substringAfterLast('.').lowercase() in pictureKinds
        }

        /** What goes in the box for new tokens: a space before them unless the box is empty or ends in one. */
        fun appended(new: List<String>, draft: String): String {
            if (new.isEmpty()) return draft
            val lead = if (draft.isEmpty() || draft.endsWith(" ") || draft.endsWith("\n")) "" else " "
            return draft + lead + new.joinToString(" ") + " "
        }

        /** The box without `token` (and the space after it). */
        fun removing(token: String, draft: String): String = draft.replace("$token ", "").replace(token, "")
    }
}

/** The sessions to seat, searched (the Mac's add-sessions search): by name, agent, model, profile and folder at once, case aside. */
object RoomSessionSearch {
    /** What a session is searched by. */
    fun words(t: TerminalInfo): String = listOfNotNull(
        t.name, t.harness, ModelName.harness(t.harness), t.model, t.model?.let(ModelName::display),
        t.modelNow, t.modelNow?.let(ModelName::display), t.profile?.name, t.workdir, t.cwd,
    ).joinToString("  ")

    fun filter(terminals: List<TerminalInfo>, query: String): List<TerminalInfo> {
        val q = query.trim()
        if (q.isEmpty()) return terminals
        return terminals.filter { words(it).contains(q, ignoreCase = true) }
    }
}

/**
 * The Markdown of a stretch of a message's plain text (the Mac's `RoomRich.markdown`): bold, italic, strikethrough and
 * links as they read (the feed's inline Markdown, `Markdown.inline`, which also closes CJK `**原因**：`); a heading's
 * line bold; a list's `-` / `*` / `+` a bullet. Lines stay as written (no reflowing), and what does not parse is shown
 * as typed. `code` is cut out before (RoomText). `lineStart`: the stretch begins a line.
 */
object RoomMarkdown {
    fun runs(s: String, lineStart: Boolean): InlineText {
        val out = ArrayList<InlineRun>()
        s.split("\n").forEachIndexed { i, raw ->
            if (i > 0) out += InlineRun("\n")
            var line = raw
            var heading = false
            if (i > 0 || lineStart) {
                val rest = headingRest(line)
                val bullet = if (rest == null) bulletRest(line) else null
                if (rest != null) { line = rest; heading = true }
                else if (bullet != null) { out += InlineRun(bullet.first + "• "); line = bullet.second }
            }
            // Spaces at the ends of a stretch are kept: they sit between it and a mention or `code`.
            val lead = line.takeWhile { it == ' ' || it == '\t' }
            val trail = if (lead.length == line.length) "" else line.takeLastWhile { it == ' ' || it == '\t' }
            val core = line.substring(lead.length, line.length - trail.length)
            out += InlineRun(lead)
            val parsed = if (core.isEmpty()) emptyList() else Markdown.inline(core).runs
            out += if (heading) parsed.map { it.copy(bold = true) } else parsed
            out += InlineRun(trail)
        }
        return InlineText.of(out)
    }

    internal fun headingRest(line: String): String? {
        val hashes = line.takeWhile { it == '#' }.length
        if (hashes !in 1..6) return null
        val after = line.substring(hashes)
        val space = after.takeWhile { it == ' ' || it == '\t' }.length
        if (space == 0) return null
        return after.substring(space)
    }

    internal fun bulletRest(line: String): Pair<String, String>? {
        val indent = line.takeWhile { it == ' ' || it == '\t' }
        val after = line.substring(indent.length)
        if (after.isEmpty() || after[0] !in "-*+") return null
        val rest = after.substring(1)
        val space = rest.takeWhile { it == ' ' || it == '\t' }.length
        if (space == 0) return null
        return indent to rest.substring(space)
    }

    /**
     * A whole message as it is drawn: its Markdown read across the seats' `@names` and its `code` (lead #2553: a
     * `**` before a `code` and its pair after it, or round an `@name`, stood as typed when each stretch between them
     * was read alone). Each name and each code stands in the Markdown as one character of its own, then comes back as
     * itself with the looks of the words round it. Text that holds such characters itself is read stretch by stretch,
     * as before.
     */
    fun message(text: String, handles: Set<String>?): List<RoomRun> {
        val pieces = RoomText.pieces(text, handles)
        val plain = { runs(text, lineStart = true).runs.map { RoomRun.Words(it) } }
        if (pieces.none { it !is RoomText.Piece.Text }) return plain()
        val drawn = if (holdsStandIns(text)) piecewise(pieces) else withStandIns(pieces) ?: piecewise(pieces)
        // Where a link goes does not change with who sits in the room (review #2614, #2644, #2713): the links as the text
        // reads with no names, one by one; any that differs (an address written with escapes or entities the names were
        // taken out of, read stretch by stretch or across them), and the text is drawn as it reads, its names as words.
        val read = plain()
        return if (targets(drawn) == targets(read)) drawn else read
    }

    /** The links' targets in order, each once where it runs on over several pieces. */
    private fun targets(runs: List<RoomRun>): List<String> {
        val out = ArrayList<String?>()
        for (run in runs) {
            val link = when (run) {
                is RoomRun.Words -> run.run.link
                is RoomRun.Mention -> run.link
                is RoomRun.Code -> run.link
            }
            if (out.lastOrNull() != link || out.isEmpty()) out += link
        }
        return out.filterNotNull()
    }

    /** The Markdown read across the names and the code, each a stand-in; null when there are more than there are stand-ins. */
    private fun withStandIns(pieces: List<RoomText.Piece>): List<RoomRun>? {
        val held = ArrayList<RoomText.Piece>()
        val source = StringBuilder()
        for (piece in pieces) {
            if (piece is RoomText.Piece.Text) {
                source.append(piece.text)
            } else if (held.size < standIns) {
                source.append((standIn + held.size).toChar())
                held += piece
            } else {
                return null
            }
        }
        val out = ArrayList<RoomRun>()
        for (run in runs(source.toString(), lineStart = true).runs) {
            var from = 0
            for ((i, c) in run.text.withIndex()) {
                val at = c.code - standIn
                if (at !in held.indices) continue
                if (i > from) out += RoomRun.Words(run.copy(text = run.text.substring(from, i)))
                out += when (val piece = held[at]) {
                    is RoomText.Piece.Mention -> RoomRun.Mention(piece.name, bold = run.bold, italic = run.italic, strikethrough = run.strikethrough, link = run.link)
                    is RoomText.Piece.Code -> RoomRun.Code(piece.text, bold = run.bold, italic = run.italic, strikethrough = run.strikethrough, link = run.link)
                    is RoomText.Piece.Text -> RoomRun.Words(run.copy(text = piece.text))
                }
                from = i + 1
            }
            if (from < run.text.length) out += RoomRun.Words(run.copy(text = run.text.substring(from)))
        }
        return out
    }

    /** Each stretch between the names and the code read alone (what [message] did before #2553). */
    private fun piecewise(pieces: List<RoomText.Piece>): List<RoomRun> {
        val out = ArrayList<RoomRun>()
        var lineStart = true
        for (piece in pieces) {
            when (piece) {
                is RoomText.Piece.Text -> runs(piece.text, lineStart).runs.mapTo(out) { RoomRun.Words(it) }
                is RoomText.Piece.Code -> out += RoomRun.Code(piece.text)
                is RoomText.Piece.Mention -> out += RoomRun.Mention(piece.name)
            }
            lineStart = when (piece) {
                is RoomText.Piece.Text -> piece.text.endsWith("\n")
                is RoomText.Piece.Code -> piece.text.endsWith("\n")
                is RoomText.Piece.Mention -> false
            }
        }
        return out
    }

    /** Private-use characters (U+E000…): what stands in the Markdown for a name or a code, one each. */
    private const val standIn = 0xE000
    private const val standIns = 0x1900

    private val numericEntity = Regex("&#(?:[xX]([0-9a-fA-F]{1,8})|([0-9]{1,10}));")

    /** The text has such a character itself, or writes one as `&#xE000;` / `&#57344;` (review #2577): read stretch by stretch. */
    private fun holdsStandIns(text: String): Boolean {
        val range = standIn.toLong() until (standIn + standIns).toLong()
        if (text.any { it.code.toLong() in range }) return true
        if (!text.contains("&#")) return false
        return numericEntity.findAll(text).any { m ->
            val value = m.groupValues[1].takeIf { it.isNotEmpty() }?.toLongOrNull(16) ?: m.groupValues[2].toLongOrNull()
            value != null && value in range
        }
    }
}

/** A piece of a message as it is drawn (RoomMarkdown.message). */
sealed class RoomRun {
    /** Words with their Markdown looks. */
    data class Words(val run: InlineRun) : RoomRun()

    /** A seat's `@name` (lower case, without the `@`), with the looks of the words round it — a link's too, in its label. */
    data class Mention(val name: String, val bold: Boolean = false, val italic: Boolean = false, val strikethrough: Boolean = false, val link: String? = null) : RoomRun()

    /** A `code`, as typed between its backticks, with the looks of the words round it — a link's too, in its label. */
    data class Code(val text: String, val bold: Boolean = false, val italic: Boolean = false, val strikethrough: Boolean = false, val link: String? = null) : RoomRun()
}

/**
 * A search hit as the search page shows it (2026-11-24 design: 命中前后一小段，命中的字高亮): one line around the first
 * place the words are found, `…` where it was cut, and where every place they are found stands in that line.
 */
object RoomSearch {
    data class Snippet(val text: String, val hits: List<IntRange>)

    fun snippet(text: String, query: String, around: Int = 24): Snippet {
        val line = text.replace(Regex("\\s+"), " ").trim()
        val q = query.trim()
        val first = if (q.isEmpty()) -1 else line.indexOf(q, ignoreCase = true)
        if (first < 0) {
            val cut = line.length > around * 2
            return Snippet(if (cut) line.take(around * 2) + "…" else line, emptyList())
        }
        val from = (first - around).coerceAtLeast(0)
        val to = (first + q.length + around).coerceAtMost(line.length)
        val lead = if (from > 0) "…" else ""
        val shown = lead + line.substring(from, to) + if (to < line.length) "…" else ""
        val hits = ArrayList<IntRange>()
        var at = line.indexOf(q, from, ignoreCase = true)
        while (at >= 0 && at + q.length <= to) {
            val start = at - from + lead.length
            hits += start until start + q.length
            at = line.indexOf(q, at + q.length, ignoreCase = true)
        }
        return Snippet(shown, hits)
    }
}

/**
 * A message cut into the stretches it is drawn in (user #191 tables, #6411 fenced code blocks): CommonMark fenced
 * code blocks (` ``` ` / `~~~`, parsed via [com.agentswitch.kit.feed.MarkdownFence]) become [Segment.Code] — pipes,
 * `@mentions`, and `#refs` inside are kept verbatim, inline ```` ```ls``` ```` stays text, and an unclosed fence runs
 * to the end. Outside fences, a line with a `|` whose next line is a separator row (`|---|:--:|`) begins a
 * [Segment.Table]. A message with neither tables nor fenced code blocks is one [Segment.Text] holding it unchanged.
 */
object RoomTables {
    sealed class Segment {
        data class Text(val text: String) : Segment()
        data class Table(val table: com.agentswitch.kit.feed.MarkdownBlock.Table) : Segment()
        data class Code(val language: String?, val text: String) : Segment()
    }

    private val separatorCell = Regex("^:?-+:?$")

    private fun cells(line: String): List<String> {
        var row = line.trim()
        if (row.startsWith("|")) row = row.drop(1)
        if (row.endsWith("|")) row = row.dropLast(1)
        return row.split("|").map { it.trim() }
    }

    /** A separator row: a `|`, and every cell dashes with an optional `:` at either end (`---`, `:--:`, `-:`). */
    internal fun isSeparator(line: String): Boolean =
        line.contains("|") && cells(line).all { separatorCell.matches(it) }

    fun segments(text: String): List<Segment> {
        val lines = text.replace("\r\n", "\n").split("\n")
        val out = ArrayList<Segment>()
        val plain = ArrayList<String>()
        var special = false
        var i = 0
        while (i < lines.size) {
            val line = lines[i]
            val opening = com.agentswitch.kit.feed.MarkdownFence.opening(line)
            if (opening != null) {
                if (plain.isNotEmpty()) { out += Segment.Text(plain.joinToString("\n")); plain.clear() }
                val body = ArrayList<String>()
                i++
                while (i < lines.size && !opening.closes(lines[i])) {
                    body += opening.body(lines[i])
                    i++
                }
                if (i < lines.size) i++ // consume closing fence; unclosed fence runs to the end
                while (body.lastOrNull()?.all { it == ' ' || it == '\t' } == true) body.removeAt(body.size - 1)
                out += Segment.Code(opening.language, body.joinToString("\n"))
                special = true
                continue
            }
            if (line.contains("|") && i + 1 < lines.size && isSeparator(lines[i + 1])) {
                var end = i + 2
                while (end < lines.size && lines[end].contains("|")) end++
                if (plain.isNotEmpty()) { out += Segment.Text(plain.joinToString("\n")); plain.clear() }
                out += Segment.Table(com.agentswitch.kit.feed.MarkdownBlock.Table(cells(line), lines.subList(i + 2, end).map(::cells)))
                special = true
                i = end
                continue
            }
            plain += line
            i++
        }
        if (!special) return listOf(Segment.Text(text))
        if (plain.isNotEmpty()) out += Segment.Text(plain.joinToString("\n"))
        // The line breaks around a table or code block are its own edges: text that only ends or starts with one loses it.
        return out.mapNotNull { s -> if (s is Segment.Text) s.text.trim('\n').takeIf { it.isNotBlank() }?.let { Segment.Text(it) } else s }
    }
}
