package com.agentswitch.android

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

/** A page that ends takes its own sheets along, never the page that took its place (lead #4183). */
class NavTest {
    private fun Nav.shown() = stack.filter { it.visible.targetState }.map { it.key }

    @Test
    fun aPageClosesWithItsSheetsAndLeavesAnotherPageOverIt() {
        val nav = Nav()
        nav.push("terminal/old") {}
        nav.present("changes") {}
        nav.push("terminal/new") {}
        nav.present("files") {}
        assertTrue(nav.shows("terminal/old"))
        nav.close("terminal/old")
        assertEquals(listOf("terminal/new", "files"), nav.shown())
        assertFalse(nav.shows("terminal/old"))
        // Once more, as when the old one is reported gone after its page was left: nothing else goes.
        nav.close("terminal/old")
        assertEquals(listOf("terminal/new", "files"), nav.shown())
    }
}
