package com.agentswitch.kit

import com.agentswitch.kit.api.APIError
import com.agentswitch.kit.api.APIEndpoint
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.EndpointKind
import com.agentswitch.kit.api.FixedEndpoint
import com.agentswitch.kit.api.RoomDetail
import com.agentswitch.kit.api.RoomPeer
import com.agentswitch.kit.api.RoomPeerSearch
import com.agentswitch.kit.api.RoomPeerTerminal
import com.agentswitch.kit.api.RoomPeersLoader
import com.agentswitch.kit.api.RoomPeersOutcome
import com.agentswitch.kit.api.SeatState
import com.agentswitch.kit.api.TerminalStatus
import com.agentswitch.kit.api.roomPeers
import com.agentswitch.kit.api.seat
import com.agentswitch.kit.support.KitJson
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.jsonPrimitive
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

class RoomPeersTests {
    private val lan = APIEndpoint(host = "192.168.1.5", port = 4713, kind = EndpointKind.Lan)

    @Test
    fun decodesPeersOnlineAndOfflineAndFallsBackToEmptyOn404() = runTest {
        val body = """
            {
              "peers": [
                {
                  "id": "node-studio",
                  "name": "Mac Studio",
                  "kind": "mac",
                  "online": true,
                  "terminals": [
                    {
                      "id": "term-9a",
                      "name": "gpu-trainer",
                      "harness": "claude-code",
                      "workdir": "/Users/dev/ml",
                      "status": "working",
                      "model": "claude-opus-5-5"
                    },
                    {
                      "id": "term-9b",
                      "name": "eval-codex",
                      "harness": "codex",
                      "workdir": "/Users/dev/eval",
                      "status": "idle",
                      "model": null
                    }
                  ]
                },
                {
                  "id": "node-linux",
                  "name": "Linux GPU",
                  "kind": "linux",
                  "online": false,
                  "terminals": []
                },
                {
                  "id": "node-empty",
                  "name": "Idle Peer",
                  "kind": null,
                  "online": true,
                  "terminals": []
                }
              ]
            }
        """.trimIndent()
        val transport = FakeTransport({ req, _ -> body.toByteArray() to httpResponse(req.url) })
        val api = AgentSwitchAPI(endpoints = FixedEndpoint(lan), transport = transport, token = "tok")
        val peers = api.roomPeers()
        assertEquals(3, peers.size)
        assertEquals("/rooms/peers", transport.requests.single().path)

        val studio = peers[0]
        assertEquals("node-studio", studio.id)
        assertEquals("Mac Studio", studio.name)
        assertTrue(studio.online)
        assertEquals(2, studio.terminals.size)
        assertEquals(TerminalStatus.Working, studio.terminals[0].terminalStatus)
        assertEquals("claude-opus-5-5", studio.terminals[0].model)
        assertNull(studio.terminals[1].model)

        val linux = peers[1]
        assertEquals("Linux GPU", linux.name)
        assertFalse(linux.online)
        assertTrue(linux.terminals.isEmpty())

        val emptyPeer = peers[2]
        assertEquals("Idle Peer", emptyPeer.name)
        assertTrue(emptyPeer.online)
        assertTrue(emptyPeer.terminals.isEmpty())

        // Older daemon returns 404 or 403 -> silent empty list.
        val old404 = FakeTransport({ req, _ -> """{"error":"not found"}""".toByteArray() to httpResponse(req.url, status = 404) })
        assertTrue(AgentSwitchAPI(endpoints = FixedEndpoint(lan), transport = old404, token = "tok").roomPeers().isEmpty())
        val old403 = FakeTransport({ req, _ -> """{"error":"forbidden"}""".toByteArray() to httpResponse(req.url, status = 403) })
        assertTrue(AgentSwitchAPI(endpoints = FixedEndpoint(lan), transport = old403, token = "tok").roomPeers().isEmpty())
    }

    @Test
    fun seatSendsNodeIdForRemoteAndOmitsCanAddAndOmitsNodeIdForLocal() = runTest {
        val seatJson = """{"seat":{"handle":"gpu","terminal":"term-9a","from":"Mac Studio","state":"busy","kit":true,"card":{"agent":"claude-code","name":"gpu","cwd":"/ml","node":"Mac Studio"}}}"""
        val transport = FakeTransport({ req, _ -> seatJson.toByteArray() to httpResponse(req.url, status = 201) })
        val api = AgentSwitchAPI(endpoints = FixedEndpoint(lan), transport = transport, token = "tok")

        // Remote seat: sends nodeId and omits canAdd even if caller passed true.
        val remoteSeat = api.seat(terminal = "term-9a", room = "r1", canAdd = true, nodeId = "node-studio")
        assertTrue(remoteSeat.isRemote)
        assertFalse(remoteSeat.waitsForSession)
        assertEquals("Mac Studio", remoteSeat.remoteNode)
        assertEquals(SeatState.Busy, remoteSeat.state)
        val remoteBody = transport.requests[0].jsonBody!!
        assertEquals("term-9a", remoteBody["terminal"]?.jsonPrimitive?.content)
        assertEquals("node-studio", remoteBody["nodeId"]?.jsonPrimitive?.content)
        assertNull(remoteBody["canAdd"])

        // Local seat: omits nodeId and preserves canAdd when explicitly set.
        api.seat(terminal = "t-local", room = "r1", canAdd = true)
        val localBody = transport.requests[1].jsonBody!!
        assertEquals("t-local", localBody["terminal"]?.jsonPrimitive?.content)
        assertNull(localBody["nodeId"])
        assertEquals(true, localBody["canAdd"]?.jsonPrimitive?.booleanOrNull)

        // POST /rooms/:id/seats 404 must surface as error and never retry without nodeId (#6152).
        val missingPeer = FakeTransport({ req, _ -> """{"error":"未找到配对节点"}""".toByteArray() to httpResponse(req.url, status = 404) })
        val missingApi = AgentSwitchAPI(endpoints = FixedEndpoint(lan), transport = missingPeer, token = "tok")
        val err = assertFailsWith<APIError.Http> { missingApi.seat(terminal = "term-9a", room = "r1", nodeId = "gone-node") }
        assertEquals(404, err.status)
        assertEquals(1, missingPeer.requests.size)
        assertEquals("gone-node", missingPeer.requests.single().jsonBody?.get("nodeId")?.jsonPrimitive?.content)
    }

    @Test
    fun remoteFederatedSeatIsDistinctFromImportedCarriedSeat() {
        val detail = KitJson.decodeFromString(
            RoomDetail.serializer(),
            """
            {
              "room": {"id": "r1"},
              "seats": [
                {"handle": "you", "kind": "user", "from": null},
                {"handle": "gpu", "terminal": "term-9a", "state": "idle", "from": "Mac Studio", "kit": true, "card": {"agent": "claude-code", "node": "Mac Studio"}},
                {"handle": "gpu-nocard", "terminal": "term-9c", "state": "offline", "from": "Mac Studio", "kit": true, "card": null},
                {"handle": "offline-box", "terminal": "term-8b", "state": "offline", "from": "Linux GPU", "kit": true, "card": {"agent": "codex", "node": "Linux GPU"}},
                {"handle": "carried", "terminal": null, "state": "exited", "from": "Old Mac", "card": {"agent": "claude-code", "node": "Old Mac"}},
                {"handle": "local", "terminal": "t1", "state": "busy", "card": {"agent": "agy"}}
              ]
            }
            """.trimIndent(),
        )
        val byHandle = detail.seats.associateBy { it.handle }
        assertTrue(byHandle.getValue("gpu").isRemote)
        assertFalse(byHandle.getValue("gpu").waitsForSession)
        assertEquals("Mac Studio", byHandle.getValue("gpu").remoteNode)

        // Remote seat with null card still resolves isRemote + Offline cleanly (#6152).
        val noCard = byHandle.getValue("gpu-nocard")
        assertTrue(noCard.isRemote)
        assertFalse(noCard.waitsForSession)
        assertEquals(SeatState.Offline, noCard.state)
        assertEquals("Mac Studio", noCard.remoteNode)

        assertTrue(byHandle.getValue("offline-box").isRemote)
        assertEquals(SeatState.Offline, byHandle.getValue("offline-box").state)

        assertFalse(byHandle.getValue("carried").isRemote)
        assertTrue(byHandle.getValue("carried").waitsForSession)

        assertFalse(byHandle.getValue("local").isRemote)
        assertFalse(byHandle.getValue("local").waitsForSession)
        assertNull(byHandle.getValue("local").remoteNode)
    }

    @Test
    fun peerSearchMatchesNameHarnessModelAndWorkdir() {
        val list = listOf(
            RoomPeerTerminal(id = "1", name = "gpu-trainer", harness = "claude-code", workdir = "/srv/ml", model = "opus"),
            RoomPeerTerminal(id = "2", name = "web-worker", harness = "codex", workdir = "/srv/web", model = "gpt-6"),
        )
        assertEquals(listOf("1", "2"), RoomPeerSearch.filter(list, "").map { it.id })
        assertEquals(listOf("1"), RoomPeerSearch.filter(list, "opus ml").map { it.id })
        assertEquals(listOf("2"), RoomPeerSearch.filter(list, "codex").map { it.id })
        assertTrue(RoomPeerSearch.filter(list, "missing").isEmpty())
    }

    @Test
    fun roomPeersThrowsOnTransientAndServerFailuresWhileKeeping403And404Silent() = runTest {
        val err500 = FakeTransport({ req, _ -> """{"error":"internal error"}""".toByteArray() to httpResponse(req.url, status = 500) })
        val http500 = assertFailsWith<APIError.Http> {
            AgentSwitchAPI(endpoints = FixedEndpoint(lan), transport = err500, token = "tok").roomPeers()
        }
        assertEquals(500, http500.status)

        val err502 = FakeTransport({ req, _ -> """{"error":"bad gateway"}""".toByteArray() to httpResponse(req.url, status = 502) })
        val http502 = assertFailsWith<APIError.Http> {
            AgentSwitchAPI(endpoints = FixedEndpoint(lan), transport = err502, token = "tok").roomPeers()
        }
        assertEquals(502, http502.status)

        val timeout = FakeTransport({ _, _ -> throw APIError.Transport("timeout") })
        assertFailsWith<APIError.Transport> {
            AgentSwitchAPI(endpoints = FixedEndpoint(lan), transport = timeout, token = "tok").roomPeers()
        }

        // RoomPeersLoader preserves 403/404 as silent Loaded(empty), surfaces 5xx/transport/unreachable as Failed, and rethrows CancellationException.
        val old404Api = AgentSwitchAPI(endpoints = FixedEndpoint(lan), transport = FakeTransport({ req, _ -> """{}""".toByteArray() to httpResponse(req.url, status = 404) }), token = "tok")
        assertEquals(RoomPeersOutcome.Loaded(emptyList()), RoomPeersLoader.load { old404Api.roomPeers() })

        val old403Direct = RoomPeersLoader.load { throw APIError.Http(403, "forbidden") }
        assertEquals(RoomPeersOutcome.Loaded(emptyList()), old403Direct)

        val failed502 = RoomPeersLoader.load { AgentSwitchAPI(endpoints = FixedEndpoint(lan), transport = err502, token = "tok").roomPeers() }
        assertTrue(failed502 is RoomPeersOutcome.Failed)
        assertTrue(failed502.message.contains("bad gateway"))

        val failedTransport = RoomPeersLoader.load { AgentSwitchAPI(endpoints = FixedEndpoint(lan), transport = timeout, token = "tok").roomPeers() }
        assertTrue(failedTransport is RoomPeersOutcome.Failed)
        assertTrue(failedTransport.message.contains("timeout"))

        val failedUnreachable = RoomPeersLoader.load { throw APIError.Unreachable }
        assertTrue(failedUnreachable is RoomPeersOutcome.Failed)
        assertTrue(failedUnreachable.message.isNotEmpty())

        assertFailsWith<CancellationException> {
            RoomPeersLoader.load { throw CancellationException("cancelled") }
        }
    }

    @Test
    fun loaderPrunesOfflineOrRemovedSelectionAndPickedTerminals() {
        val peers = listOf(
            RoomPeer(
                id = "node-a",
                name = "Mac Studio",
                online = true,
                terminals = listOf(RoomPeerTerminal(id = "t1", name = "train")),
            ),
            RoomPeer(id = "node-b", name = "Linux GPU", online = false, terminals = emptyList()),
        )
        assertEquals("node-a", RoomPeersLoader.pruneSelectedNode("node-a", peers))
        assertNull(RoomPeersLoader.pruneSelectedNode("node-b", peers))
        assertNull(RoomPeersLoader.pruneSelectedNode("node-gone", peers))
        assertNull(RoomPeersLoader.pruneSelectedNode(null, peers))

        val picked = setOf("node-a" to "t1", "node-a" to "t-exited", "node-b" to "t2", "node-gone" to "t3")
        assertEquals(setOf("node-a" to "t1"), RoomPeersLoader.prunePickedRemote(picked, peers))
        assertTrue(RoomPeersLoader.prunePickedRemote(emptySet(), peers).isEmpty())
    }
}
