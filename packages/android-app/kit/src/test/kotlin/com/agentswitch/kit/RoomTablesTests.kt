package com.agentswitch.kit

import com.agentswitch.kit.api.RoomTables
import com.agentswitch.kit.api.RoomTables.Segment
import com.agentswitch.kit.feed.MarkdownBlock
import kotlin.test.Test
import kotlin.test.assertEquals

/** A room message cut into text and tables (user #191). */
class RoomTablesTests {
    private fun table(header: List<String>, vararg rows: List<String>) = Segment.Table(MarkdownBlock.Table(header, rows.toList()))

    @Test
    fun aMessageWithoutATableIsOneTextUnchanged() {
        val text = "@web 看一下\n\na | b 不是表\n- 列表\n"
        assertEquals(listOf(Segment.Text(text)), RoomTables.segments(text))
    }

    @Test
    fun textBeforeAndAfterATable() {
        val text = "@web 字段如下：\n| 字段 | 类型 |\n|---|:--:|\n| `token` | string |\n| expiresAt | **number** |\n这样可以吗？"
        assertEquals(
            listOf(
                Segment.Text("@web 字段如下："),
                table(listOf("字段", "类型"), listOf("`token`", "string"), listOf("expiresAt", "**number**")),
                Segment.Text("这样可以吗？"),
            ),
            RoomTables.segments(text),
        )
    }

    @Test
    fun twoTables() {
        val text = "a | b\n--- | ---\n1 | 2\n\n中间\n| c |\n|---|\n| 3 |"
        assertEquals(
            listOf(table(listOf("a", "b"), listOf("1", "2")), Segment.Text("中间"), table(listOf("c"), listOf("3"))),
            RoomTables.segments(text),
        )
    }

    @Test
    fun barsInACodeBlockAreCodeNotATable() {
        val text = "看这段：\n```\n| a | b |\n|---|---|\n| 1 | 2 |\n```\n完"
        assertEquals(
            listOf(
                Segment.Text("看这段："),
                Segment.Code(null, "| a | b |\n|---|---|\n| 1 | 2 |"),
                Segment.Text("完"),
            ),
            RoomTables.segments(text),
        )
    }

    @Test
    fun fencedCodeBlocksWithLanguageTildeAndNestedBackticks() {
        val text = "@web 命令如下：\n```bash\n# @web #42 不应解析\ncurl -s https://example.com/api | jq .\n```\n\n~~~kotlin\nval sample = \"```not-a-fence```\"\nprintln(sample)\n~~~"
        assertEquals(
            listOf(
                Segment.Text("@web 命令如下："),
                Segment.Code("bash", "# @web #42 不应解析\ncurl -s https://example.com/api | jq ."),
                Segment.Code("kotlin", "val sample = \"```not-a-fence```\"\nprintln(sample)"),
            ),
            RoomTables.segments(text),
        )
    }

    @Test
    fun inlineTripleBacktickSpanIsNotAFence() {
        val text = "直接跑 ```ls``` 看看，不要开围栏"
        assertEquals(listOf(Segment.Text(text)), RoomTables.segments(text))
    }

    @Test
    fun unclosedFenceRunsToEndAndStripsOpeningIndent() {
        val text = "日志：\n  ```text\n  项目     状态   说明\n  Mac      已过   #6411 @mac-agy\n  Android  测试中"
        assertEquals(
            listOf(
                Segment.Text("日志："),
                Segment.Code("text", "项目     状态   说明\nMac      已过   #6411 @mac-agy\nAndroid  测试中"),
            ),
            RoomTables.segments(text),
        )
    }

    @Test
    fun mixedCodeBlockAndPipeTableWithCrlf() {
        val text = "对照：\r\n````md\r\n```\r\n| not | table |\r\n|---|---|\r\n```\r\n````\r\n| 端 | 结果 |\r\n|---|---|\r\n| Android | OK |"
        assertEquals(
            listOf(
                Segment.Text("对照："),
                Segment.Code("md", "```\n| not | table |\n|---|---|\n```"),
                table(listOf("端", "结果"), listOf("Android", "OK")),
            ),
            RoomTables.segments(text),
        )
    }

    @Test
    fun aHeaderWithoutASeparatorIsNotATable() {
        val text = "| a | b |\n| 1 | 2 |"
        assertEquals(listOf(Segment.Text(text)), RoomTables.segments(text))
        assertEquals(listOf(Segment.Text("x | y\n---")), RoomTables.segments("x | y\n---"))
    }

    @Test
    fun aTableEndsAtTheFirstLineWithoutABar() {
        val text = "| a |\n|---|\n| 1 |\n后面\n| 2 |"
        assertEquals(listOf(table(listOf("a"), listOf("1")), Segment.Text("后面\n| 2 |")), RoomTables.segments(text))
    }
}
