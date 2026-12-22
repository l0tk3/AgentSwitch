package com.agentswitch.kit.feed

import java.net.URLDecoder

/**
 * A Markdown file opened (user #1764, lead #1765, #4183; iOS `MarkdownFile`): shown rendered, its source a tap away;
 * one over [renderedUpTo] shown as its source only, so a large one does not hold the page up. A relative link in it to
 * another Markdown file within its folder (`other.md`, `sub/a.md#part`) opens that one in the preview (lead #1809).
 */
object MarkdownFile {
    /** The largest file shown rendered. */
    const val renderedUpTo: Long = 1L shl 20

    /** What a link that is not opened is told (lead #1809). */
    const val onlyBeside = "Only relative links within the same folder can be opened."

    /** `.md` or `.markdown`, any case. */
    fun isMarkdown(path: String): Boolean {
        val name = path.trimEnd('/').substringAfterLast('/')
        val dot = name.lastIndexOf('.')
        return dot > 0 && name.substring(dot + 1).lowercase() in setOf("md", "markdown")
    }

    private val schemed = Regex("^([A-Za-z][A-Za-z0-9+.\\-]*):(.*)$", RegexOption.DOT_MATCHES_ALL)

    /** A link's path without its `#part` and `?query`, its `%20`s read; null when they can not be. */
    private fun path(link: String): String? = try {
        // `+` is itself in a path, a space only in a form.
        URLDecoder.decode(link.substringBefore('#').substringBefore('?').replace("+", "%2B"), "UTF-8")
    } catch (_: IllegalArgumentException) {
        null
    }

    /** A link to a Markdown file not on the web: kept as a link in the preview, to be opened (`target`) or said why not. */
    fun isFileLink(link: String): Boolean {
        val scheme = schemed.find(link)
        if (scheme != null && scheme.groupValues[1].lowercase() != "file") return false
        return path(scheme?.groupValues?.get(2) ?: link)?.let(::isMarkdown) ?: false
    }

    /**
     * Where a link of `file`'s leads, opened in the preview: only one relative to `file`'s folder and within it (lead
     * #1809) — not an absolute path, `file://`, `//host`, nor one up out of the folder; `.` and `..` taken.
     */
    fun target(link: String, file: String): String? {
        if (schemed.containsMatchIn(link)) return null
        val to = path(link) ?: return null
        if (to.startsWith("/") || !isMarkdown(to)) return null
        val below = ArrayList<String>()
        for (part in to.split("/")) when (part) {
            "", "." -> Unit
            ".." -> if (below.isEmpty()) return null else below.removeAt(below.size - 1)
            else -> below += part
        }
        if (below.isEmpty()) return null
        val folder = file.split("/").filter { it.isNotEmpty() }.dropLast(1)
        return (if (file.startsWith("/")) "/" else "") + (folder + below).joinToString("/")
    }
}
