package com.agentswitch.kit.api

/**
 * A message named by its number in another's words (`#1572`, lead #1582, #4183; iOS `RoomRefs`): a link a tap follows
 * to it. Only a `#` standing alone: not after a letter, a digit, `/`, `&` or `_` (`C#`, an address's `/#123`, HTML's
 * `&#123;`, `foo_#1`), the digits not followed by a letter or a digit — Latin ones: Chinese is written right against it
 * (`见#12里说的`); at most 9 of them, not starting with 0; not in code (`inline`, a ``` block); only a number the room
 * has (lead #1586); not an agent's prompt's `[Image #4]` or `[Pasted text #1 +12 lines]`, nor a file's `[File #1]`.
 */
object RoomRefs {
    /** The links' own scheme: the page's link action takes them, nothing outside it does. */
    private const val scheme = "roommsg:"

    fun link(seq: Int): String = "$scheme$seq"

    /** The number a link of this kind is to; null for any other link. */
    fun seq(link: String): Int? = if (link.startsWith(scheme)) link.substring(scheme.length).toIntOrNull()?.takeIf { it > 0 } else null

    /** What numbers a room has: up to its last, those it is known to have deleted and those cleared left out. */
    data class Known(val last: Int, val deleted: Set<Int> = emptySet(), val cleared: Int? = null) {
        fun has(seq: Int): Boolean = seq in 1..last && seq !in deleted && !RoomClear.gone(seq, cleared)
    }

    /** `range`: where it stands, the `#` included. */
    data class Ref(val range: IntRange, val seq: Int)

    /** The numbers written alone in `text`. */
    fun refs(text: String): List<Ref> {
        val out = ArrayList<Ref>()
        var i = 0
        while (i < text.length) {
            if (text[i] != '#' || (i > 0 && (latin(text[i - 1]) || text[i - 1] in "/&_"))) { i++; continue }
            var end = i + 1
            while (end < text.length && text[end] in '0'..'9') end++
            val digits = end - i - 1
            if (digits !in 1..9 || text[i + 1] == '0' || (end < text.length && latin(text[end])) || placeholder(text, i, end)) { i++; continue }
            out += Ref(i until end, text.substring(i + 1, end).toInt())
            i = end
        }
        return out
    }

    private fun latin(c: Char): Boolean = c in 'a'..'z' || c in 'A'..'Z' || c in '0'..'9'

    private val pastedTail = Regex(" \\+[0-9]+ lines]")

    /**
     * A number of what was pasted into an agent's prompt, not a message's (lead #1720): `[Image #4]`, `[Pasted text #1
     * +12 lines]` — exactly so, case and all. A file's too (lead #3223): `[File #1]`, `[File 周报.pdf #2]`, the `[File `
     * on the line.
     */
    private fun placeholder(text: String, hash: Int, end: Int): Boolean {
        if (text.startsWith("]", end)) {
            if (text.startsWith("[Image ", hash - 7)) return true
            // Back to the `[` it is in, no further than a `]` or the line's start: a long line is not walked again for
            // each number in it (review #3235).
            for (k in hash - 1 downTo 0) when (text[k]) {
                '[' -> return text.startsWith("[File ", k)
                ']', '\n', '\r' -> return false
            }
        }
        return text.startsWith("[Pasted text ", hash - 13) && pastedTail.matchesAt(text, end)
    }

    /** The lines of a message, from 0, that are in a ``` block, its fences among them. */
    private fun fenced(source: String): Set<Int> {
        val out = HashSet<Int>()
        var open = false
        source.split("\n").forEachIndexed { i, line ->
            val fence = line.trimStart(' ', '\t').startsWith("```")
            if (open || fence) out += i
            if (fence) open = !open
        }
        return out
    }

    /**
     * A message as it is drawn (`RoomMarkdown.message` of `source`) with the numbers alone in its words linked, where
     * they are not code and not a link already, and the room has them. A name is no letter before a `#`, as it is drawn
     * apart.
     */
    fun linked(runs: List<RoomRun>, source: String, known: Known): List<RoomRun> {
        if ('#' !in source) return runs
        val plain = StringBuilder()
        // Where each run begins in what is read.
        val starts = runs.map { run ->
            plain.length.also {
                plain.append(when (run) { is RoomRun.Words -> run.run.text; is RoomRun.Code -> run.text; is RoomRun.Mention -> "\uE000" })
            }
        }
        val fences = fenced(source)
        var line = 0
        var at = 0
        val links = refs(plain.toString()).filter { ref ->
            while (at < ref.range.first) if (plain[at++] == '\n') line++
            line !in fences && known.has(ref.seq)
        }.filter { ref ->
            // Every run it is in is plain words.
            runs.indices.none { i ->
                val run = runs[i]
                val until = if (i + 1 < runs.size) starts[i + 1] else plain.length
                starts[i] <= ref.range.last && until > ref.range.first && (run !is RoomRun.Words || run.run.code || run.run.link != null)
            }
        }
        if (links.isEmpty()) return runs
        val out = ArrayList<RoomRun>()
        runs.forEachIndexed { i, run ->
            if (run !is RoomRun.Words) { out += run; return@forEachIndexed }
            val text = run.run.text
            fun words(from: Int, to: Int, link: String?) {
                if (to > from) out += RoomRun.Words(run.run.copy(text = text.substring(from, to), link = link ?: run.run.link))
            }
            var from = 0
            for (ref in links) {
                val a = (ref.range.first - starts[i]).coerceAtLeast(0)
                val b = (ref.range.last + 1 - starts[i]).coerceAtMost(text.length)
                if (b <= a) continue
                words(from, a, null)
                words(a, b, link(ref.seq))
                from = b
            }
            words(from, text.length, null)
        }
        return out
    }
}
