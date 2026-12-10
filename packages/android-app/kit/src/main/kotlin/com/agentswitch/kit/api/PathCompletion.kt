package com.agentswitch.kit.api

// A folder path completed the way zsh does it (2026-12-10, user #310: 任何需要输入路径的地方都应该加上zsh级别的目录补全和
// 提示; path-completion/brief.md), as the Mac's `PathCompletion` does it. The pure part: what is typed split into the
// folder to list and the word being completed, the folders that match it, and what Tab writes. The folders come from
// the Mac's own `GET /files` ([folder]); on the phone a tap on one takes it.

object PathCompletion {
    /**
     * What is typed, split at its last `/`. [head]: kept in the field, everything up to and with the last `/` (`~/`
     * where nothing was); [folder]: the folder listed for it, as the service takes it (`/…`, `~` or `~/…`); [word]: the
     * word being completed.
     */
    data class Split(val head: String, val folder: String, val word: String)

    /** `~/Desktop/Pro` → `~/Desktop/` and `Pro`. `Des` and `~` → the home folder, written `~/`; a relative `a/b` is under it too. */
    fun split(typed: String): Split {
        val text = typed.trimStart(' ')
        if (text == "~") return Split("~/", "~", "")
        val slash = text.lastIndexOf('/')
        if (slash < 0) return Split("~/", "~", text)
        val head = text.substring(0, slash + 1)
        val word = text.substring(slash + 1)
        if (head.startsWith("/") || head.startsWith("~/")) return Split(head, head, word)
        return Split("~/$head", "~/$head", word)
    }

    /** Hidden folders are asked for only while the word starts with `.`. */
    fun wantsHidden(typed: String): Boolean = split(typed).word.startsWith(".")

    /** A level's folders by name: folders and links to folders; never a locked one. */
    fun folders(level: MacFolder): List<String> = level.entries.filter {
        !it.locked && (it.kind == MacFileEntry.Kind.Dir || (it.kind == MacFileEntry.Kind.Link && it.link?.kind == "dir"))
    }.map { it.name }

    /**
     * The names that match [word], in zsh's order: starting with it as typed; else starting with it whatever the case;
     * else holding it whatever the case. Sorted without regard to case.
     */
    fun matches(names: List<String>, word: String): List<String> {
        val sorted = names.sortedWith(String.CASE_INSENSITIVE_ORDER)
        if (word.isEmpty()) return sorted
        sorted.filter { it.startsWith(word) }.ifEmpty { null }?.let { return it }
        sorted.filter { it.startsWith(word, ignoreCase = true) }.ifEmpty { null }?.let { return it }
        return sorted.filter { it.contains(word, ignoreCase = true) }
    }

    /** The longest start the names share, compared without regard to case and written as the first one has it. */
    fun commonPrefix(names: List<String>): String {
        val first = names.firstOrNull() ?: return ""
        var length = first.length
        for (name in names.drop(1)) {
            var n = 0
            while (n < minOf(first.length, name.length) && first[n].lowercaseChar() == name[n].lowercaseChar()) n++
            length = minOf(length, n)
        }
        return first.substring(0, length)
    }

    /** What Tab does: the text becomes [Write.text]; or the folders are gone through one at a time; or none matches. */
    sealed interface Tab {
        data class Write(val text: String) : Tab
        data object Cycle : Tab
        data object None : Tab
    }

    /** What the first Tab does to [typed], given the folders matching it. */
    fun tab(typed: String, matches: List<String>): Tab {
        val s = split(typed)
        if (matches.size == 1) return Tab.Write(s.head + matches[0] + "/")
        if (matches.isEmpty()) return Tab.None
        val prefix = commonPrefix(matches)
        // The start they share, where it adds to the word or puts its case right (`do` → `Do`), as on the Mac.
        if (prefix.length >= s.word.length && prefix != s.word && matches.all { it.startsWith(prefix, ignoreCase = true) }) return Tab.Write(s.head + prefix)
        return Tab.Cycle
    }

    /** A folder taken: the head with its name and `/`, ready for the next level. */
    fun taken(name: String, head: String): String = head + name + "/"

    /** While cycling: the head with the name, no `/`. */
    fun cycled(name: String, head: String): String = head + name

    /** Where in [name] the [word] matched (shown in full ink), or null. */
    fun matchedRange(name: String, word: String): IntRange? {
        if (word.isEmpty()) return null
        val at = name.indexOf(word, ignoreCase = true)
        return if (at < 0) null else at until at + word.length
    }
}
