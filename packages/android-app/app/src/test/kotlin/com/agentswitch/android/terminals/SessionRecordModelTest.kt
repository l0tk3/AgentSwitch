package com.agentswitch.android.terminals

import com.agentswitch.kit.api.APIEndpoint
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.EndpointKind
import com.agentswitch.kit.api.FixedEndpoint
import com.agentswitch.kit.api.HTTPRequest
import com.agentswitch.kit.api.HTTPResponse
import com.agentswitch.kit.api.HTTPTransport
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.runBlocking
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** Verifies ETag / `304 Not Modified` polling and session-switch reset in [SessionRecordModel] (#6312). */
class SessionRecordModelTest {
    @Test
    fun refreshSendsIfNoneMatchHandles304AndResetsOnFollow() = runBlocking {
        val headers = mutableListOf<Map<String, String>>()
        var version = 1
        val transport = object : HTTPTransport {
            override suspend fun send(request: HTTPRequest): Pair<ByteArray, HTTPResponse> {
                headers += request.headers
                val etag = "\"v$version\""
                if (request.headers["If-None-Match"] == etag) {
                    return ByteArray(0) to HTTPResponse(304, mapOf("ETag" to etag))
                }
                val body = """{"session":{"harness":"codex","id":"s1","cwd":"/w","title":"t","lastText":"","updatedAt":$version,"active":true},"items":[{"id":"$version","type":"answer","ts":$version,"text":"reply $version"}],"more":false,"cursor":0,"rev":"r$version"}"""
                return body.toByteArray() to HTTPResponse(200, mapOf("Content-Type" to "application/json", "ETag" to etag))
            }

            override suspend fun <T> stream(request: HTTPRequest, read: suspend (HTTPResponse, Flow<ByteArray>) -> T): T = error("unused")
        }
        val api = AgentSwitchAPI(
            endpoints = FixedEndpoint(APIEndpoint(host = "192.0.2.1", port = 4713, kind = EndpointKind.Lan)),
            transport = transport,
            token = "fake",
        )
        val model = SessionRecordModel()
        model.follow("codex", "s1")

        // First read: 200 OK with ETag "v1"
        assertTrue(model.refresh(api))
        assertTrue(model.loaded)
        assertEquals(listOf("reply 1"), model.items.map { it.text })
        assertNull(headers[0]["If-None-Match"])

        // Second poll: sends If-None-Match "v1", gets 304 -> returns false and keeps items
        assertFalse(model.refresh(api))
        assertEquals("\"v1\"", headers[1]["If-None-Match"])
        assertEquals(listOf("reply 1"), model.items.map { it.text })

        // New record version: gets 200 OK with ETag "v2" -> returns true and updates items
        version = 2
        assertTrue(model.refresh(api))
        assertEquals("\"v1\"", headers[2]["If-None-Match"])
        assertEquals(listOf("reply 2"), model.items.map { it.text })

        // Switching sessions clears ETag so the new session starts fresh
        model.follow("codex", "s2")
        assertTrue(model.refresh(api))
        assertNull(headers[3]["If-None-Match"])
    }
}
