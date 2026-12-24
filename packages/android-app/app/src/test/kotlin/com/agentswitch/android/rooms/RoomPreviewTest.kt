package com.agentswitch.android.rooms

import androidx.compose.ui.graphics.Color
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
            text = "Check **release** and `api.md` on [docs](https://example.com/a)\nNext https://example.org/b",
            classic = true,
            ink = Color.Black,
            base = Color.White,
            signal = Color.Blue,
            code = Color.LightGray,
        )

        // Markdown markers are parsed away and newlines flattened into spaces
        assertEquals("Check release and api.md on docs Next https://example.org/b", rendered.text)
        assertFalse(rendered.text.contains("**"))
        assertFalse(rendered.text.contains("`"))
        assertFalse(rendered.text.contains("\n"))

        // Bold and inline code styles are applied
        assertTrue(rendered.spanStyles.any { it.item.fontWeight == FontWeight.Bold })
        assertTrue(rendered.spanStyles.any { it.item.fontFamily == Fonts.mono && it.item.background == Color.LightGray })

        // No clickable LinkAnnotation spans remain so row taps are never swallowed
        assertTrue(rendered.getLinkAnnotations(0, rendered.length).isEmpty())
    }
}
