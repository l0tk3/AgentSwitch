package com.agentswitch.kit.api

/**
 * The files a message names in its words (docs/chatroom-v0.md §9.3; user #934: session 在群里发的图我都看不到), shown
 * under it as the files it came with are: a picture by its path anywhere in the text — whole (`/Users/…/shot.png`), or
 * from the folder its writer works in (`shots/a.png`) — and any file a Markdown link or image points at
 * (`![](out/chart.png)`, `[报告](docs/report.pdf)`). Another file only named in the text stays text. The Mac gives each
 * through the room's route when it is under a member's folder (or came with a message). The iPhone's and the Mac's
 * `RoomTextFiles` are the same rules.
 */
object RoomTextFiles {
    /** The most a message's words add. */
    const val limit = 8
    val pictureKinds = setOf("png", "jpg", "jpeg", "gif", "heic", "webp", "tiff", "bmp")

    private const val separators = "`'\"()（）「」『』【】<>，。、；：！？,;|*"
    private val link = Regex("""!?\[[^\]\n]*\]\(\s*<?([^)\s>]+)>?(?:\s+"[^"\n]*")?\s*\)""")

    /** The whole paths [text] names, in the order they stand, each once; [cwd]: the folder its writer works in (null: only whole paths are read). */
    fun paths(text: String, cwd: String?): List<String> {
        val out = ArrayList<String>()
        fun add(raw: String, any: Boolean) {
            if (out.size >= limit) return
            val path = resolved(raw, cwd) ?: return
            if ((any || isPicture(path)) && path !in out) out.add(path)
        }
        var rest = text
        for (m in link.findAll(text)) {
            add(m.groupValues[1], any = true)
            rest = rest.replace(m.value, " ")
        }
        for (word in rest.split { it.isWhitespace() || it in separators }) {
            val w = word.trimEnd('.', ',', '!', '?', ':')
            if ('.' in w) add(w, any = false)
        }
        return out
    }

    /** The files shown under [message]: those it came with, then those its words name; none under a deleted one. What is paged through is these too ([RoomPictureSet]). */
    fun shown(message: RoomMessage, cwd: String?): List<String> =
        if (message.deleted) emptyList() else message.files + paths(message.text, cwd).filter { it !in message.files }

    fun isPicture(path: String): Boolean = extension(path).lowercase() in pictureKinds

    private fun extension(path: String): String {
        val name = path.substringAfterLast('/')
        val dot = name.lastIndexOf('.')
        return if (dot > 0) name.substring(dot + 1) else ""
    }

    /** [raw] as a whole path: as it is, or under [cwd]; null for an address, `~`, or what does not look like a path. */
    internal fun resolved(raw: String, cwd: String?): String? {
        var p = raw.removePrefix("file://")
        p = try { java.net.URLDecoder.decode(p.replace("+", "%2B"), "UTF-8") } catch (_: Exception) { p }
        if (p.isEmpty() || "://" in p || p.startsWith("~") || p.startsWith("#") || p.startsWith("mailto:") || p.startsWith("@")) return null
        if (p.any { it == '\u0000' || it == '\n' || it == '\r' } || extension(p).isEmpty()) return null
        if (!p.startsWith("/")) {
            if (cwd == null || !cwd.startsWith("/")) return null
            p = "$cwd/$p"
        }
        val parts = ArrayList<String>()
        for (part in p.split('/')) {
            when (part) {
                "", "." -> continue
                ".." -> { if (parts.isEmpty()) return null; parts.removeAt(parts.size - 1) }
                else -> parts.add(part)
            }
        }
        return if (parts.isEmpty()) null else "/" + parts.joinToString("/")
    }
}

/** A string split wherever [at] is true. */
private fun String.split(at: (Char) -> Boolean): List<String> {
    val out = ArrayList<String>()
    val b = StringBuilder()
    for (c in this) if (at(c)) { if (b.isNotEmpty()) { out.add(b.toString()); b.clear() } } else b.append(c)
    if (b.isNotEmpty()) out.add(b.toString())
    return out
}
