package com.agentswitch.android.rooms

import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import com.agentswitch.android.design.Fonts
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class RoomPreviewTest {

    @Test
    fun previewRendersInlineMarkdownAndStripsLinksAndNewlines() {
        val rendered = RoomWords.preview(
            text = "Check **release**, *notes*, and `api.md` on [docs](https://example.com/a)\nNext https://example.org/b",
            classic = true,
            ink = Color.Black,
            base = Color.White,
            signal = Color.Blue,
            code = Color.LightGray,
        )

        // Markdown markers are parsed away and newlines flattened into spaces
        assertEquals("Check release, notes, and api.md on docs Next https://example.org/b", rendered.text)
        assertFalse(rendered.text.contains("**"))
        assertFalse(rendered.text.contains("*"))
        assertFalse(rendered.text.contains("`"))
        assertFalse(rendered.text.contains("\n"))

        // Bold, italic, and inline code styles are applied
        assertTrue(rendered.spanStyles.any { it.item.fontWeight == FontWeight.Bold })
        assertTrue(rendered.spanStyles.any { it.item.fontStyle == FontStyle.Italic })
        assertTrue(rendered.spanStyles.any { it.item.fontFamily == Fonts.mono && it.item.background == Color.LightGray })

        // No clickable LinkAnnotation spans remain so row taps are never swallowed
        assertTrue(rendered.getLinkAnnotations(0, rendered.length).isEmpty())
    }

    @Test
    fun previewSupportsTopicHandlesWithoutLinks() {
        val rendered = RoomWords.preview(
            text = "结论：@daemon 按 `api.md` **合入** [PR](https://example.com/1)",
            classic = true,
            ink = Color.Black,
            base = Color.White,
            signal = Color.Blue,
            code = Color.LightGray,
            handles = setOf("daemon"),
        )

        assertEquals("结论：@daemon 按 api.md 合入 PR", rendered.text)
        assertTrue(rendered.spanStyles.any { it.item.color == Color.Blue })
        assertTrue(rendered.spanStyles.any { it.item.fontFamily == Fonts.mono && it.item.background == Color.LightGray })
        assertTrue(rendered.spanStyles.any { it.item.fontWeight == FontWeight.Bold })
        assertTrue(rendered.getLinkAnnotations(0, rendered.length).isEmpty())
    }

    @Test
    fun previewStripsFencedCodeDelimitersWhileKeepingInlineCodeAndCodeBody() {
        // Fence on line 1 + language + closing fence
        val fenced = RoomWords.preview(
            text = "```bash\n./gradlew :kit:test\n```",
            classic = true,
            ink = Color.Black,
            base = Color.White,
            signal = Color.Blue,
            code = Color.LightGray,
        )
        assertEquals("./gradlew :kit:test", fenced.text)
        assertFalse(fenced.text.contains("```"))
        assertFalse(fenced.text.contains("bash"))

        // Truncated unclosed fence + tilde fence + inline `code` & ```ls``` preserved
        val mixed = RoomWords.preview(
            text = "先跑 ```ls``` 和 `git status`：\n```kotlin\nval x = 1",
            classic = true,
            ink = Color.Black,
            base = Color.White,
            signal = Color.Blue,
            code = Color.LightGray,
        )
        assertEquals("先跑 ls 和 git status： val x = 1", mixed.text)
        assertFalse(mixed.text.contains("```"))
        assertFalse(mixed.text.contains("kotlin"))
        assertTrue(mixed.spanStyles.any { it.item.fontFamily == Fonts.mono && it.item.background == Color.LightGray })

        val tilde = RoomWords.preview(
            text = "修改：\n~~~diff\n- old\n+ new\n~~~",
            classic = false,
            ink = Color.White,
            base = Color.Black,
            signal = Color.Magenta,
            code = Color.DarkGray,
        )
        assertEquals("修改： - old + new", tilde.text)
        assertFalse(tilde.text.contains("~~~"))
        assertFalse(tilde.text.contains("diff"))
    }
}
