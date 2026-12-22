package com.agentswitch.android.rooms

import com.agentswitch.kit.api.APIEndpoint
import com.agentswitch.kit.api.APIError
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.EndpointKind
import com.agentswitch.kit.api.FixedEndpoint
import com.agentswitch.kit.api.HTTPRequest
import com.agentswitch.kit.api.HTTPResponse
import com.agentswitch.kit.api.HTTPTransport
import com.agentswitch.kit.api.RoomFiles
import com.agentswitch.kit.api.asMacFileSource
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertNull
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.async
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.runBlocking

/** A picture asked of one Mac, refused after another was chosen: neither is asked for more (review #4552). */
class RoomPictureSwitchTest {
    /** Has no room files; gives a thumbnail. Answers once [gate] is open. */
    private class Mac(private val status: Int = 404) : HTTPTransport {
        val asked = mutableListOf<String>()
        val gate = CompletableDeferred<Unit>()
        val api = AgentSwitchAPI(endpoints = FixedEndpoint(APIEndpoint(host = "192.0.2.1", port = 1, kind = EndpointKind.Lan)), transport = this, token = "made-up")
        override suspend fun send(request: HTTPRequest): Pair<ByteArray, HTTPResponse> {
            val path = java.net.URI(request.url).path
            asked += path
            gate.await()
            return if (path == "/files/thumbnail") byteArrayOf(1, 2, 3) to HTTPResponse(200, mapOf("Content-Type" to "image/png"))
            else """{"error":"no"}""".toByteArray() to HTTPResponse(status, mapOf("Content-Type" to "application/json"))
        }
        override suspend fun <T> stream(request: HTTPRequest, read: suspend (HTTPResponse, Flow<ByteArray>) -> T): T = error("not used")
    }

    private var session = 1
    private fun room() = RoomPageModel("r", files = RoomFiles(folder = "/work/shared"), opened = 1, session = { session })

    /** In the room's folder, and elsewhere on the Mac. */
    private val paths = listOf("/work/shared/a.png", "/work/project/a.png")

    @Test
    fun aRefusalAfterTheSwitchAsksForNothingMore() = runBlocking {
        for (path in paths) {
            session = 1
            val a = Mac()
            val room = room()
            val got = async(start = CoroutineStart.UNDISPATCHED) { room.pictureBytes(a.api, a.api.asMacFileSource(), path) }
            assertEquals(1, a.asked.size, path)
            session = 2
            a.gate.complete(Unit)
            assertNull(got.await(), path)
            assertEquals(1, a.asked.size, "$path: ${a.asked}")
        }
    }

    @Test
    fun onTheSameMacItIsReadAsOneOfItsFiles() = runBlocking {
        for (path in paths) {
            val a = Mac().apply { gate.complete(Unit) }
            assertEquals(3, room().pictureBytes(a.api, a.api.asMacFileSource(), path)?.size, path)
            assertEquals(listOf("/files/thumbnail"), a.asked.drop(1), path)
        }
        val large = Mac(413).apply { gate.complete(Unit) }
        assertFailsWith<APIError.Http> { room().pictureBytes(large.api, large.api.asMacFileSource(), paths[0]) }
        assertEquals(1, large.asked.size)
    }
}
