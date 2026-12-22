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
    fun empty() { PasswordBook.mac = null; PasswordBook.entries = null }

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
}
