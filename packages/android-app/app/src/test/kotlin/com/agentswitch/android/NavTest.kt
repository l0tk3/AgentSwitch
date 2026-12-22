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

    @Test
    fun aPageDoneAfterItWasLeftTakesNoOtherAway() {
        val nav = Nav()
        nav.push("passwords") {}
        nav.push("form") {}
        val leave = nav.leaveLater { true }
        nav.pop()
        leave()
        assertEquals(listOf("passwords"), nav.shown())
        // Opened again meanwhile: the new one is not the one that asked.
        nav.push("form") {}
        leave()
        assertEquals(listOf("passwords", "form"), nav.shown())
        nav.leaveLater { true }()
        assertEquals(listOf("passwords"), nav.shown())
    }

    /** Another Mac was switched to: the page is the same entry, its form the other Mac's (review #4421). */
    @Test
    fun whatAnEarlierMacAnswersClosesNoPage() {
        val nav = Nav()
        nav.push("profiles") {}
        nav.push("profiles/codex/new") {}
        val a = Any()
        val b = Any()
        var mac = a
        val leave = nav.leaveLater { mac === a }
        mac = b
        leave()
        assertEquals(listOf("profiles", "profiles/codex/new"), nav.shown())
        // Back on the Mac that was asked: its page goes.
        mac = a
        leave()
        assertEquals(listOf("profiles"), nav.shown())
    }

    @Test
    fun backToAPageTakesWhatIsOverIt() {
        val nav = Nav()
        nav.push("room:r") {}
        nav.present("roomtasks:r") {}
        nav.push("roomtopic:r:5") {}
        nav.backTo("room:r")
        assertEquals(listOf(true, false, false), nav.stack.map { it.visible.targetState })
        // One on its way out does not stand for a new one.
        nav.push("roomtopic:r:5") {}
        assertTrue(nav.shows("roomtopic:r:5"))
        // A tab's own page: everything over the tabs.
        nav.backTo("room:desk")
        assertTrue(nav.isEmpty)
    }

    /** Every page of the Mac before goes, sheets too; one that stays does, and one opened after is not taken along (lead #4416). */
    @Test
    fun anotherMacTakesThePagesOfTheOneBefore() {
        val nav = Nav()
        nav.push("room:r") {}
        nav.present("newterminal") {}
        nav.present("files", stays = true) {}
        nav.present("pair", stays = true) {}
        nav.anotherMac()
        // Gone from the stack, not on their way out: nothing of theirs runs once more, against the other Mac (review #4455).
        assertEquals(listOf("files", "pair"), nav.stack.map { it.key })
        assertEquals(listOf("files", "pair"), nav.shown())
        nav.dismiss("pair")
        nav.dismiss("files")
        assertTrue(nav.isEmpty)
        nav.push("room:r") {}
        assertEquals(listOf("room:r"), nav.shown())
    }

    @Test
    fun theKeyboardIsLetGoBeforeAPageComesOverAndNotWhenOneGoes() {
        val nav = Nav()
        val seen = mutableListOf<List<String>>()
        nav.covering = { seen += nav.shown() }
        nav.push("room") {}
        nav.present("members") {}
        assertEquals(listOf(emptyList(), listOf("room")), seen, "before the new one is there, so its own box can take it")
        // Already there: nothing comes over, the keyboard stays.
        nav.present("members") {}
        // Mention: the card goes and the room's box is written in.
        nav.pop()
        assertEquals(2, seen.size)
    }
}
