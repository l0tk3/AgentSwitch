package com.agentswitch.kit

import com.agentswitch.kit.api.*
import kotlinx.coroutines.test.runTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertTrue

/** Settings › Storage (docs/files-v0.md §17; the iPhone's StorageRoutesTests): the report, clearing, a room's files removed. */
class StorageRoutesTests {
    private val lan = APIEndpoint(host = "192.168.1.5", port = 4713, kind = EndpointKind.Lan)
    private fun api(transport: FakeTransport) = AgentSwitchAPI(endpoints = FixedEndpoint(lan), transport = transport, token = "tok")

    private val report = """{"rooms":[{"id":"r2","name":"周报","bytes":10,"files":1},{"id":"r1","name":"设计","bytes":5000000,"files":34}],
        "places":[{"key":"release-update","group":"cache","label":"下载的更新包","note":"n","bytes":900,"items":1,"busy":"更新正在下载或等待安装"},
        {"key":"room-folders","group":"orphan","label":"已删除群的共享文件夹","note":"n","bytes":2048,"items":2},
        {"key":"uploads","group":"orphan","label":"没发出去的上传","note":"n","bytes":100,"items":3}]}"""
    private val cleared = """{"results":[{"key":"uploads","bytes":100,"items":3},{"key":"room-folders","bytes":1024,"items":1,"left":"废纸篓拿不走 1 个"},
        {"key":"attachments","bytes":0,"items":0,"left":"…","held":[{"code":"no-copies","count":2},{"code":"unsure","count":1}]},
        {"key":"release-update","bytes":0,"items":0,"error":"更新正在下载","code":"updating"},
        {"key":"terminal-files","bytes":0,"items":0,"error":"新的原因","code":"later"}],"report":{"rooms":[],"places":[]}}"""
    private val removed = """{"results":[{"path":"shots/a.png","size":70},{"path":"../x","error":"不在共享文件夹里"},
        {"path":"_room/a.md","error":"群自己的记录","code":"record"},{"path":"b","error":"新的原因","code":"later"}],"freed":70}"""

    @Test
    fun theReportClearingAndRemoving() = runTest {
        val transport = FakeTransport({ req, _ ->
            when (req.path) { "/storage" -> report; "/storage/clear" -> cleared; else -> removed }.toByteArray() to httpResponse(req.url)
        })
        val api = api(transport)
        val got = api.storage()
        assertEquals(listOf("设计", "周报"), got.roomsBySize.map { it.name })
        assertEquals(listOf("release-update"), got.caches.map { it.key })
        assertEquals("Updating", got.caches[0].busyWords)
        assertEquals(listOf(false, true, true), got.places.map { it.clearable })
        assertEquals(listOf("room-folders", "uploads"), got.orphans.map { it.key })
        assertEquals("4.8 MB · 34 files", StorageWords.room(got.roomsBySize[0]))
        assertEquals("10 B · 1 file", StorageWords.room(got.roomsBySize[1]))
        assertEquals(listOf("Downloaded Updates", "Deleted Channel Folders", "Unsent Uploads"), got.places.map { it.name })
        assertEquals("以后的一项", StorageReport.Place("later", "cache", "以后的一项").name)

        val done = api.clearStorage(listOf("uploads", "room-folders"))
        assertEquals("Freed 1.1 KB.", StorageWords.freed(done.freed))
        // By code where the app knows it; a Mac before's words, or a code not known, as the service says them.
        assertEquals(
            listOf(
                "Deleted Channel Folders: 废纸篓拿不走 1 个",
                "Closed Terminal Attachments: Kept attachments from 2 terminals: they hold pictures this Mac keeps no copies of, and old sessions would lose them. Kept the files of 1 terminal that may still be in use.",
                "Downloaded Updates: An update is downloading or waiting to install. Try again once it is installed.",
                "Closed Terminal Config Files: 新的原因",
            ),
            done.problems(emptyMap()),
        )
        assertEquals("Kept attachments from 1 terminal: they hold pictures no copy could be made of.", StorageWords.held("pictures", 1))

        val gone = api.removeRoomFiles(listOf("shots/a.png", "../x"), room = "r 1")
        assertEquals(70, gone.freed)
        assertEquals(listOf("不在共享文件夹里", "The channel's own record; not deleted.", "新的原因"), gone.results.mapNotNull { it.errorWords })
        assertEquals(listOf("GET /storage", "POST /storage/clear", "POST /rooms/r 1/files/remove"), transport.requests.map { "${it.method} ${it.path}" })
        assertEquals("""{"keys":["uploads","room-folders"]}""", transport.requests[1].body?.decodeToString())
        assertEquals("""{"paths":["shots/a.png","../x"]}""", transport.requests[2].body?.decodeToString())
    }

    @Test
    fun anOlderMacSaysSo() = runTest {
        val transport = FakeTransport({ req, _ -> """{"error":"not found"}""".toByteArray() to httpResponse(req.url, status = 404) })
        assertEquals(404, assertFailsWith<APIError.Http> { api(transport).storage() }.status)
    }

    @Test
    fun theQuestionsAndQuickPicks() {
        val trash = StorageReport.Place("room-folders", "orphan", bytes = 2048, items = 2)
        val uploads = StorageReport.Place("uploads", "orphan", bytes = 1024, items = 1)
        assertEquals("Move to Trash", StorageWords.clearWord(listOf(trash)))
        assertEquals("Clear", StorageWords.clearWord(listOf(trash, uploads)))
        assertEquals(StorageWords.Question("Clear Deleted Channel Folders?", "About 2.0 KB will be freed. The folders go to the Trash, where they can be restored."), StorageWords.clearQuestion(listOf(trash)))
        assertEquals("Clear These 2 Items?", StorageWords.clearQuestion(listOf(trash, uploads)).title)
        assertTrue(StorageWords.clearQuestion(listOf(uploads)).message.endsWith("This cannot be undone."))
        assertEquals("Delete 1 file (2.0 KB)?", StorageWords.removeQuestion(1, 2048).title)
        val day = 86_400_000L
        val files = listOf(RoomFile("a.PNG", 1, 99 * day), RoomFile("b.md", 1, 60 * day), RoomFile("c.jpg", 1, 10 * day), RoomFile("d.md", 1, 70 * day))
        assertEquals(setOf("a.PNG", "c.jpg"), StorageWords.pictures(files))
        assertEquals(setOf("b.md", "c.jpg", "d.md"), StorageWords.older(files, now = 100 * day))
    }

    @Test
    fun aRequestThatWentOutUnansweredIsNotSaidToHaveDoneNothing() {
        assertTrue(StorageWords.failure(APIError.Transport("timeout"), "Not cleared").startsWith("No answer from the Mac; it may still have finished."))
        assertTrue(StorageWords.failure(APIError.Transport("refused", unsent = true), "Not cleared").startsWith("Not cleared: "))
        assertEquals("Not deleted: no", StorageWords.failure(APIError.Http(500, "no"), "Not deleted"))
    }
}
