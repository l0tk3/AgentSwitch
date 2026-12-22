package com.agentswitch.android.terminals

import kotlin.test.Test
import kotlin.test.assertEquals

/** New Terminal's folder, each Mac's its own (lead #4448). */
class TerminalFoldersTest {
    private val kept = mutableMapOf<String, String>()
    private val folders = TerminalFolders(kept::get) { key, value -> if (value == null) kept.remove(key) else kept[key] = value }

    @Test
    fun eachMacHasItsOwn() {
        folders.keep("~/one", "a")
        assertEquals("", folders.folder("b"))
        folders.keep("~/two", "b")
        assertEquals("~/one", folders.folder("a"))
        folders.forget("a")
        assertEquals("", folders.folder("a"))
        assertEquals("~/two", folders.folder("b"))
    }

    @Test
    fun theOneOfBeforeGoesToTheFirstMacOnly() {
        kept["terminal.folder"] = "~/old"
        folders.adopt("a")
        assertEquals(mapOf("terminal.folder.a" to "~/old"), kept.toMap())
        folders.adopt("b")
        assertEquals("", folders.folder("b"))
    }

    @Test
    fun itReplacesNothingKeptAndGoesWithoutAMac() {
        kept["terminal.folder"] = "~/old"
        folders.keep("~/one", "a")
        folders.adopt("a")
        assertEquals(mapOf("terminal.folder.a" to "~/one"), kept.toMap())
        kept["terminal.folder"] = "~/old"
        folders.adopt(null)
        assertEquals(mapOf("terminal.folder.a" to "~/one"), kept.toMap())
    }
}
