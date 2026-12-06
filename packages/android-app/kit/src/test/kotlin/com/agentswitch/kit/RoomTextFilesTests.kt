package com.agentswitch.kit

import com.agentswitch.kit.api.RoomTextFiles
import kotlin.test.Test
import kotlin.test.assertEquals

class RoomTextFilesTests {
    @Test
    fun picturesAnywhereAndLinkedFiles() {
        val text = """
        截图在 `shots/login.png`，全图 /Users/me/web/out/full.jpg。
        ![图表](out/chart.png) 和 [报告](docs/report.pdf)，还有 src/app.ts 改了。
        网页 https://example.com/a.png 不算，~/x.png 也不算。（./b.png）
        """.trimIndent()
        assertEquals(
            listOf("/Users/me/web/out/chart.png", "/Users/me/web/docs/report.pdf", "/Users/me/web/shots/login.png", "/Users/me/web/out/full.jpg", "/Users/me/web/b.png"),
            RoomTextFiles.paths(text, "/Users/me/web"),
        )
    }

    @Test
    fun withoutAFolderOnlyWholePaths() = assertEquals(listOf("/tmp/b.png"), RoomTextFiles.paths("a.png /tmp/b.png", null))

    @Test
    fun dotsAndRepeats() = assertEquals(listOf("/w/up.png", "/w/p/c.png"), RoomTextFiles.paths("../up.png a/../c.png c.png ../../../x.png", "/w/p"))
}
