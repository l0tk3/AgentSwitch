package com.agentswitch.kit

import com.agentswitch.kit.api.APIError
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.FixedEndpoint
import com.agentswitch.kit.api.RoomCarry
import com.agentswitch.kit.api.RoomDetail
import com.agentswitch.kit.api.RoomImported
import com.agentswitch.kit.api.RoomInfo
import com.agentswitch.kit.api.RoomLife
import com.agentswitch.kit.api.RoomSeat
import com.agentswitch.kit.api.RoomSummary
import com.agentswitch.kit.api.exportRoom
import com.agentswitch.kit.api.importRoom
import com.agentswitch.kit.support.KitJson
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** A room carried to another node (room-export/phones-brief.md): `from`, the result's sentence, the brought members. */
class RoomCarryTests {
    private val lan = com.agentswitch.kit.api.APIEndpoint(host = "192.0.2.1", port = 4713, kind = com.agentswitch.kit.api.EndpointKind.Lan)

    @Test
    fun fromIsReadWhereItIsAndAbsentWhereNot() {
        val detail = KitJson.decodeFromString(RoomDetail.serializer(), """{"room":{"id":"r"},"seats":[
            {"handle":"you","kind":"user","from":null},
            {"handle":"ada","terminal":null,"state":"exited","from":"Studio","card":{"agent":"claude-code","node":"Studio"}},
            {"handle":"bo","terminal":"t-1","state":"idle"}]}""")
        val (you, ada, bo) = detail.seats
        assertEquals("Studio", ada.from)
        assertTrue(ada.waitsForSession)
        assertNull(bo.from)
        assertFalse(bo.waitsForSession)
        assertFalse(you.waitsForSession)
        // Gone from the room: nothing to give it.
        assertFalse(ada.copy(left = 1L).waitsForSession)
    }

    @Test
    fun broughtMembersAreNotEndedOnesAndAreSaidApart() {
        fun seat(h: String, state: String, from: String? = null) = RoomSeat(handle = h, terminal = if (from == null) "t-$h" else null, stateName = state, from = from)
        val d = RoomDetail(RoomInfo("r"), seats = listOf(RoomSeat(handle = RoomSeat.you, kind = "user"), seat("ada", "exited", "Studio"), seat("bo", "exited"), seat("cy", "exited", "Laptop")))
        assertEquals(listOf("bo"), RoomLife.ended(d))
        assertEquals("@bo 的会话已经结束。", RoomLife.endedSays(d))
        assertEquals("@ada @cy 是跟着群从 Laptop、Studio 搬来的，这里还没有会话，消息送不到它们。", RoomCarry.broughtSays(d))
        assertNull(RoomCarry.broughtSays(d.copy(seats = d.seats.filter { it.from == null })))
        assertEquals("跟着群从 Studio 搬来，这里还没有它的会话。给它一个这个节点上正在运行的会话，名字、头像和说过的话都不变。", RoomCarry.cardSays("Studio"))
    }

    @Test
    fun aMoveAndAnImportAreSaidInASentence() {
        val done = KitJson.decodeFromString(RoomImported.serializer(), """{"room":{"id":"n","name":"登录接口"},"files":3,"missing":0}""")
        assertEquals(
            "已搬到 Studio：新群“登录接口”，带了 3 个文件。原来的成员保留名字和头像，还没有会话：点成员头像，给它换一个那个节点上的会话。这里的群保持原样。",
            RoomCarry.imported(done, at = "Studio"),
        )
        assertEquals(
            "已导入为新群“登录接口”。有 2 个附件在原节点上已经不在了。原来的成员保留名字和头像，还没有会话：点成员头像，给它换一个这个节点上的会话。",
            RoomCarry.imported(RoomImported(RoomSummary(id = "n", name = "登录接口"), files = 0, missing = 2), at = null),
        )
    }

    @Test
    fun anArchiveIsSentFromItsFileOnce() = kotlinx.coroutines.test.runTest {
        val file = java.io.File.createTempFile("room", ".zip").apply { writeBytes(byteArrayOf(1, 2, 3)) }
        try {
            var fails = false
            val transport = FakeTransport({ req, _ -> if (fails) throw APIError.Transport("lost") else """{"room":{"id":"n","name":"a"},"files":1}""".toByteArray() to httpResponse(req.url) })
            val api = AgentSwitchAPI(endpoints = FixedEndpoint(lan), transport = transport, token = "tok")
            assertEquals("n", api.importRoom(file).room.id)
            val sent = transport.requests.single()
            assertEquals("POST", sent.method)
            assertEquals("/rooms/import", sent.path)
            assertEquals("application/octet-stream", sent.header("Content-Type"))
            assertEquals("Bearer tok", sent.header("Authorization"))
            assertEquals(listOf<Byte>(1, 2, 3), sent.body?.toList())
            // The Mac may have made the room: not sent again.
            fails = true
            assertFailsWith<APIError.Transport> { api.importRoom(file) }
            assertEquals(2, transport.requests.size)
        } finally {
            file.delete()
        }
    }

    @Test
    fun anExportIsWrittenToItsFileUpToTheLimit() = kotlinx.coroutines.test.runTest {
        val dir = java.nio.file.Files.createTempDirectory("export").toFile()
        try {
            val file = java.io.File(dir, "a/room.zip")
            suspend fun export(chunks: List<ByteArray>, headers: Map<String, String> = emptyMap(), status: Int = 200) {
                val transport = FakeTransport(streamHandler = { _, _ -> Triple(com.agentswitch.kit.api.HTTPResponse(status, headers), chunks, null) })
                AgentSwitchAPI(endpoints = FixedEndpoint(lan), transport = transport, token = "tok").exportRoom("r", file, limit = 100_000)
                assertEquals("/rooms/r/export", transport.requests.single().path)
            }
            export(listOf(ByteArray(60_000), ByteArray(40_000)))
            assertEquals(100_000, file.length())
            // Said to be too long, or found to be: refused, and nothing left.
            assertFailsWith<java.io.IOException> { export(listOf(ByteArray(1)), mapOf("Content-Length" to "100001")) }
            assertFailsWith<java.io.IOException> { export(listOf(ByteArray(60_000), ByteArray(40_001))) }
            assertFalse(file.exists())
            assertEquals("没有这个群", assertFailsWith<APIError.Http> { export(listOf("""{"error":"没有这个群"}""".toByteArray()), status = 404) }.message)
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun theArchiveIsNamedAsTheServiceNamesIt() {
        assertEquals("登录 接口.agentswitch-room.zip", RoomCarry.archiveName("登录/接口"))
        assertEquals("a b.agentswitch-room.zip", RoomCarry.archiveName("  a :  b "))
        assertEquals("room.agentswitch-room.zip", RoomCarry.archiveName("///"))
    }
}
