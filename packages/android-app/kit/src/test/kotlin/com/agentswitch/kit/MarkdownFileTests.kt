package com.agentswitch.kit

import com.agentswitch.kit.feed.Markdown
import com.agentswitch.kit.feed.MarkdownFile
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** A Markdown file shown rendered, its links to others beside it (iOS MarkdownFileTests). Made-up paths only. */
class MarkdownFileTests {
    @Test
    fun whatIsMarkdown() {
        assertTrue(MarkdownFile.isMarkdown("/Users/dev/notes/README.md"))
        assertTrue(MarkdownFile.isMarkdown("docs/Guide.MARKDOWN"))
        for (no in listOf("notes.mdx", "md", ".md", "a.md/b", "")) assertFalse(MarkdownFile.isMarkdown(no), no)
    }

    @Test
    fun aLinkBesideItLeadsWhereItSays() {
        val notes = "/Users/dev/notes/a.md"
        assertEquals("/Users/dev/notes/other.md", MarkdownFile.target("other.md", notes))
        assertEquals("/Users/dev/notes/sub/b.md", MarkdownFile.target("./sub/b.md#part", notes))
        assertEquals("/Users/dev/notes/c.markdown", MarkdownFile.target("sub/../c.markdown", notes))
        assertEquals("/Users/dev/notes/My Notes+1.md", MarkdownFile.target("My%20Notes+1.md", notes))
        assertEquals("/Users/dev/notes/计划.md", MarkdownFile.target("%E8%AE%A1%E5%88%92.md", notes))
        assertEquals("docs/plan.md", MarkdownFile.target("plan.md", "docs/a.md"))
        // Out of the folder, written so too; absolute; another scheme or host; not Markdown; not to be read.
        for (no in listOf(
            "../docs/c.md", "%2e%2e/c.md", "sub/../../c.md", "%2Fabs/z.md", "/abs/z.MD", "file:///abs/z.md", "file:z.md", "//host/z.md",
            "https://example.com/a.md", "agentswitch://pair/a.md", "shot.png", "#part", "", "bad%zz.md",
        )) assertNull(MarkdownFile.target(no, notes), no)
        for (kept in listOf("/abs/z.md", "file:///abs/z.md", "../c.md", "//host/z.md")) assertTrue(MarkdownFile.isFileLink(kept), kept)
        for (no in listOf("shot.png", "https://example.com/a.md", "agentswitch://pair/a.md")) assertFalse(MarkdownFile.isFileLink(no), no)
    }

    @Test
    fun itsLinksAreKeptOnlyWhereAsked() {
        val text = "见 [另一篇](other.md)、[坏的](agentswitch://pair/a.md) 和 [官网](https://example.com)"
        assertEquals(listOf("https://example.com"), Markdown.inline(text).runs.mapNotNull { it.link })
        assertEquals(listOf("other.md", "https://example.com"), Markdown.inline(text, MarkdownFile::isFileLink).runs.mapNotNull { it.link })
    }
}
