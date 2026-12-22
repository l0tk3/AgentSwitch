package com.agentswitch.kit

import com.agentswitch.kit.storage.PhoneStorage
import com.agentswitch.kit.storage.PhoneStorage.Part
import java.io.File
import java.util.UUID
import kotlin.io.path.createTempDirectory
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

/** User #1032: what the phone keeps, how big, cleared — and only that (the iPhone's PhoneStorageTests). */
class PhoneStorageTests {
    private val caches: File = createTempDirectory("phone-storage").toFile()

    @AfterTest
    fun away() { PhoneStorage.clock = System::currentTimeMillis; caches.deleteRecursively() }

    private fun at(path: String) = File(caches, path)
    private fun put(path: String, bytes: Int = 10) = at(path).apply { parentFile.mkdirs(); writeBytes(ByteArray(bytes)) }
    private fun all() = Part.entries.flatMap { PhoneStorage.folders(it, caches) }

    @Test
    fun eachPartIsMeasuredAndClearedAlone() {
        put("agentswitch-files/mac/ab/notes.md", 5_000)
        put("responses/0123/aa.json", 3_000)
        put("record-pictures/Image 1.png", 2_000)
        // Not ours to clear: a file on its way to the Mac, the system's own.
        put("uploads/u1/photo.jpg", 9_000)
        put("WebView/x", 9_000)
        assertEquals(listOf(5_000L, 3_000L, 2_000L), Part.entries.map { PhoneStorage.bytes(PhoneStorage.folders(it, caches)) })
        PhoneStorage.clear(PhoneStorage.folders(Part.Files, caches) + PhoneStorage.folders(Part.Temporary, caches))
        assertEquals(listOf(0L, 3_000L, 0L), Part.entries.map { PhoneStorage.bytes(PhoneStorage.folders(it, caches)) })
        assertTrue(at("uploads/u1/photo.jpg").exists() && at("WebView/x").exists())
        // Nothing there is nothing.
        PhoneStorage.clear(listOf(at("none")))
        assertEquals(0, PhoneStorage.bytes(listOf(at("none"))))
    }

    /** Review #1116, #1299: a file downloading, one there yet or not; the rest of the same folders goes. */
    @Test
    fun whatIsInUseStaysThroughAClearing() {
        put("agentswitch-files/mac/ab/notes.md"); put("agentswitch-files/mac/cd/old.pdf")
        val downloading = at("agentswitch-files/mac/ab")
        val coming = at("agentswitch-files/mac/ef")
        // Held twice: it stays until both are done (review #1308).
        PhoneStorage.hold(downloading); PhoneStorage.hold(downloading); PhoneStorage.hold(coming)
        PhoneStorage.clear(all())
        assertTrue(at("agentswitch-files/mac/ab/notes.md").exists())
        assertFalse(at("agentswitch-files/mac/cd").exists())
        PhoneStorage.release(downloading)
        PhoneStorage.clear(all())
        assertTrue(downloading.exists())
        PhoneStorage.release(downloading)
        PhoneStorage.clear(all())
        assertFalse(downloading.exists())
        PhoneStorage.release(coming)
        PhoneStorage.clear(all())
        assertEquals(emptyList(), caches.list()!!.toList())
    }

    /** Handed to another app, which never says it is done: kept for it a while, then it goes like the rest. */
    @Test
    fun aFileHandedToAnotherAppIsKeptForAWhile() {
        var now = 1_000L
        PhoneStorage.clock = { now }
        val shared = put("agentswitch-files/rooms/x/设计.zip")
        put("agentswitch-files/rooms/y/old.zip")
        PhoneStorage.lend(shared)
        PhoneStorage.clear(all())
        assertTrue(shared.exists())
        assertFalse(at("agentswitch-files/rooms/y").exists())
        now += PhoneStorage.lentFor
        PhoneStorage.clear(all())
        assertFalse(at("agentswitch-files").exists())
    }

    /** Opened while the clearing is under way (review #1311): asked again as each thing is taken. */
    @Test
    fun whatIsOpenedMidwayStays() {
        put("agentswitch-files/mac/ab/notes.md"); put("responses/1/a.json"); put("record-pictures/old.png")
        val opened = at("record-pictures/new")
        PhoneStorage.clear(all()) { file ->
            if (file.name == "responses") { PhoneStorage.hold(opened); put("record-pictures/new/Image 1.png") }
        }
        assertTrue(at("record-pictures/new/Image 1.png").exists())
        assertFalse(at("record-pictures/old.png").exists())
        PhoneStorage.release(opened)
        assertEquals(listOf("record-pictures"), caches.list()!!.toList())
    }

    /** What a clearing moved aside and did not delete goes next time; what is only named alike does not (review #1329). */
    @Test
    fun whatWasLeftAsideGoesNextTime() {
        val left = ".cleared-" + UUID.randomUUID()
        put("$left/a"); put(".cleared-notes"); put(".cleared-")
        PhoneStorage.clear(all())
        assertEquals(setOf(".cleared-notes", ".cleared-"), caches.list()!!.toSet())
    }

    // review #4332
    @Test fun holdParentWhileWalking() {
        val lent = put("agentswitch-files/mac/ab/lent")
        val open = put("agentswitch-files/mac/ab/new")
        val dir = open.parentFile
        PhoneStorage.lend(lent)
        var held=false
        try {
            PhoneStorage.clear(all()) { f -> if (f==open) { PhoneStorage.hold(dir);held=true } }
            assertTrue(held)
            assertTrue(lent.exists())
            assertTrue(open.exists())
        } finally {if(held)PhoneStorage.release(dir)}
    }

    @Test fun linkOutOfCache() {
        val upload = put("uploads/work/new")
        val link = at("agentswitch-files/out")
        link.parentFile.mkdirs()
        java.nio.file.Files.createSymbolicLink(link.toPath(),upload.parentFile.toPath())
        PhoneStorage.clear(all())
        assertTrue(upload.exists())
    }

    @Test fun linkNotMeasured() {
        val upload = put("uploads/work/new")
        val link = at("agentswitch-files/out")
        link.parentFile.mkdirs()
        java.nio.file.Files.createSymbolicLink(link.toPath(),upload.parentFile.toPath())
        assertEquals(0L,PhoneStorage.bytes(all()))
    }

    @Test fun sameTitleExports() {
        val rooms=at("agentswitch-files/rooms")
        fun export(value:String):File {
            PhoneStorage.clear(listOf(rooms))
            val dir=File(rooms,UUID.randomUUID().toString())
            return File(dir,"同名.zip").also {PhoneStorage.lend(it);dir.mkdirs();it.writeText(value)}
        }
        val a=export("A")
        val b=export("B")
        PhoneStorage.clear(all())
        assertEquals("A",a.readText());assertEquals("B",b.readText())
    }
}
