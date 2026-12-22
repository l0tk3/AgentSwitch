package com.agentswitch.android.files

import com.agentswitch.kit.storage.PhoneStorage
import java.io.File
import java.nio.file.Files
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNotEquals
import kotlin.test.assertTrue
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking

/** A copy given to another app stays what was given (review #4518). */
class DownloadsTest {
    private val root = Files.createTempDirectory("downloads").toFile()
    private val dir = File(root, "room")

    @AfterTest
    fun clean() { root.deleteRecursively() }

    @Test
    fun theSamePathFetchedAgainIsAnotherFile() = runBlocking {
        val a = Downloads(dir)
        val given = a.take("demo.png") { it.writeText("A") }
        PhoneStorage.lend(given)
        a.close()
        PhoneStorage.clear(listOf(root))
        // Another Mac's, of the same room number and path; and once more on the same page.
        val b = Downloads(dir)
        val other = b.take("demo.png") { it.writeText("B") }
        val again = b.take("demo.png") { it.writeText("B2") }
        assertNotEquals(given, other)
        assertEquals(listOf("A", "B", "B2"), listOf(given, other, again).map { it.readText() })
        assertEquals("demo.png", given.name)
        b.close()
        assertEquals("A", given.readText())
        assertFalse(other.exists() || again.exists(), "not handed out: gone with the page")
    }

    @Test
    fun itStaysWhileThePageIsOpenThroughAClearing() = runBlocking {
        val page = Downloads(dir)
        val file = page.take("a.txt") {
            it.writeText("half")
            PhoneStorage.clear(listOf(root))
            it.appendText(" whole")
        }
        PhoneStorage.clear(listOf(root))
        assertEquals("half whole", file.readText())
        page.drop(file)
        assertFalse(file.parentFile.exists())
        page.close()
    }

    @Test
    fun oneThatDoesNotComeOrComesTooLateLeavesNothing() = runBlocking {
        val page = Downloads(dir)
        assertFailsWith<IllegalStateException> { page.take("a.txt") { it.writeText("half"); error("lost") } }
        assertTrue(dir.listFiles().orEmpty().isEmpty())
        assertFailsWith<CancellationException> { page.take("a.txt") { it.writeText("late"); page.close() } }
        assertTrue(dir.listFiles().orEmpty().isEmpty())
        assertFailsWith<CancellationException> { page.take("a.txt") { error("not asked for") } }
        Unit
    }
}
