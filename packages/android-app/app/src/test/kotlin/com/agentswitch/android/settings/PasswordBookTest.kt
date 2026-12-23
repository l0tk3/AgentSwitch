package com.agentswitch.android.settings

import com.agentswitch.kit.api.PasswordEntry
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

/** The one book held is of one Mac: what another still answers does not take its place (review #4405). Made-up entries. */
class PasswordBookTest {
    private val b = listOf(PasswordEntry("b", "B"))

    @AfterTest
    fun empty() { PasswordBook.clear() }

    @Test
    fun aLateSaveOrDeleteOnAnotherMacLeavesTheBook() {
        PasswordBook.keep("B", b)
        PasswordBook.put("A", PasswordEntry("a", "A"))
        PasswordBook.drop("A", "b")
        assertEquals(b, PasswordBook.of("B"))
        assertNull(PasswordBook.of("A"))
    }

    @Test
    fun itsOwnAreKeptInOrder() {
        PasswordBook.keep("B", b)
        PasswordBook.put("B", PasswordEntry("a", "A"))
        PasswordBook.put("B", PasswordEntry("b", "Z"))
        assertEquals(listOf("A", "Z"), PasswordBook.of("B")?.map { it.name })
        PasswordBook.drop("B", "a")
        assertEquals(listOf("Z"), PasswordBook.of("B")?.map { it.name })
    }

    @Test
    fun roomBooksAreIsolatedFromGlobalAndOtherRooms() {
        val r1 = listOf(PasswordEntry("r1e", "Room 1"))
        val r2 = listOf(PasswordEntry("r2e", "Room 2"))
        PasswordBook.keep("B", b, room = null)
        PasswordBook.keep("B", r1, room = "room-1")
        PasswordBook.keep("B", r2, room = "room-2")
        PasswordBook.put("B", PasswordEntry("added", "Added"), room = "room-1")
        PasswordBook.drop("B", "r2e", room = "room-2")
        assertEquals(listOf("B"), PasswordBook.of("B", room = null)?.map { it.name })
        assertEquals(listOf("Added", "Room 1"), PasswordBook.of("B", room = "room-1")?.map { it.name })
        assertEquals(emptyList(), PasswordBook.of("B", room = "room-2"))
        // Switching Mac drops all rooms of the previous Mac.
        PasswordBook.keep("C", b, room = null)
        assertNull(PasswordBook.of("B", room = "room-1"))
        assertNull(PasswordBook.of("C", room = "room-1"))
    }
}
