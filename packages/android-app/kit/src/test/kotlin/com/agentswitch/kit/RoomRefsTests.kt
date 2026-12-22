package com.agentswitch.kit

import com.agentswitch.kit.api.RoomMarkdown
import com.agentswitch.kit.api.RoomRefs
import com.agentswitch.kit.api.RoomRun
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** `#1572` in a message, a link to that message (lead #1582, #4183; iOS RoomRefsTests). */
class RoomRefsTests {
    private fun seqs(text: String) = RoomRefs.refs(text).map { it.seq }

    @Test
    fun numbersStandingAlone() {
        assertEquals(listOf(1572, 12), seqs("看 #1572 和 #12。"))
        assertEquals(listOf(7), seqs("#7"))
        assertEquals(listOf(33, 34, 35), seqs("（#33）、#34，#35"))
        assertEquals(listOf(1557), seqs("@lead #1557 收到"))
        assertEquals(listOf(12, 1572), seqs("见#12里说的，#1572的截图"))
    }

    @Test
    fun notAPartOfSomethingElse() {
        for (text in listOf("C#12 F#3 a#1 9#2", "https://example.com/#123 and /#4", "&#123; foo_#1 x&#5", "#ff00ff #a1 #", "#1234567890", "")) assertEquals(emptyList(), seqs(text), text)
        assertEquals(listOf(4, 5), seqs("#12abc #4_ #5."))
        assertEquals(listOf(123456789), seqs("#123456789"))
        assertEquals(listOf(10), seqs("#0 #012 #10"))
    }

    @Test
    fun aLinkAndBack() {
        assertEquals(1572, RoomRefs.seq(RoomRefs.link(1572)))
        for (link in listOf("https://example.com/1572", "roommsg:0", "roommsg:x", "roommsg:-1", "roommsg:")) assertNull(RoomRefs.seq(link), link)
    }

    @Test
    fun pastedPlaceholdersAreNotMessages() {
        assertEquals(emptyList(), seqs("看 [Image #4] 和 [Pasted text #1 +12 lines]"))
        assertEquals(listOf(4, 3, 5, 6), seqs("Image #4] [Image #3 x [image #5] [Image #6"))
        assertEquals(listOf(2, 7, 8), seqs("[Pasted text #2 +lines] [Pasted text #7 +3 line] [pasted text #8 +1 lines]"))
        assertEquals(listOf(12), seqs("[Image #4] 见 #12"))
        assertEquals(emptyList(), seqs("[File #1] 和 [File 周报 v2.pdf #2]，[Image #3] [File #4]"))
        assertEquals(listOf(4, 5, 6, 7, 8, 9), seqs("File #4] [File #5 x [file #6] [Files #7] [File a] #8] [File a\n#9]"))
        assertEquals(List(4000) { 1 }, seqs("#1] ".repeat(4000)))
    }

    private val known = RoomRefs.Known(last = 40, deleted = setOf(12))

    /** What is linked of a message as it is drawn, and that its words stay as they were. */
    private fun links(text: String, handles: Set<String> = setOf("lead")): List<Pair<String, Int>> {
        val drawn = RoomMarkdown.message(text, handles)
        val out = RoomRefs.linked(drawn, text, known)
        fun words(runs: List<RoomRun>) = runs.joinToString("") { when (it) { is RoomRun.Words -> it.run.text; is RoomRun.Code -> "`${it.text}`"; is RoomRun.Mention -> "@${it.name}" } }
        assertEquals(words(drawn), words(out))
        return out.filterIsInstance<RoomRun.Words>().mapNotNull { w -> w.run.link?.let(RoomRefs::seq)?.let { w.run.text to it } }
    }

    @Test
    fun onlyNumbersTheRoomHas() {
        assertTrue(known.has(40) && known.has(1))
        assertFalse(known.has(41) || known.has(12) || known.has(0))
        assertEquals(listOf("#3" to 3, "#40" to 40), links("#3 #12 #41 #40"))
    }

    @Test
    fun inWordsNotInCodeNorAnotherLink() {
        assertEquals(listOf("#5" to 5), links("see #5 and `#6` [#7](https://example.com) x`a`#8"))
        assertEquals(listOf("#9" to 9, "#3" to 3), links("@lead **见 #9**，- #3"))
        assertEquals(listOf("#1" to 1, "#2" to 2), links("- #1\n# 标题 #2"))
        // Bold in the middle of it: each piece leads there.
        assertEquals(listOf("#" to 13, "13" to 13), links("#**13**"))
    }

    @Test
    fun notInAFencedBlock() {
        assertEquals(listOf("#1" to 1, "#3" to 3), links("看 #1\n```\nlet x = #2\n```\n再看 #3"))
        assertEquals(listOf("#1" to 1), links("#1\n  ```swift\n#2 @lead `x`\n#3"))
    }
}
