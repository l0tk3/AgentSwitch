import XCTest
@testable import AgentSwitchMacCore

/// Cross-node room federation contract tests (`#6064`): `GET /rooms/peers`, `POST /rooms/:id/seats` with `nodeId`,
/// and distinguishing live remote seats (`isRemote`) from archive-imported seats (`waitsForSession`).
final class RoomPeersTests: XCTestCase {
    func testDecodesOnlineAndOfflinePeersWithDefaults() throws {
        let json = #"""
        {
          "peers": [
            {
              "id": "peer-studio",
              "name": "Mac Studio",
              "kind": "mac",
              "online": true,
              "terminals": [
                {"id": "t-1", "name": "studio-claude", "harness": "claude-code", "workdir": "/Users/you/Projects/API", "status": "working", "model": "claude-sonnet-4-6"},
                {"id": "t-2", "name": "", "harness": "codex", "workdir": "", "status": "waiting", "model": ""}
              ]
            },
            {
              "id": "peer-mini",
              "name": "Mac mini",
              "kind": null,
              "online": false,
              "terminals": []
            },
            {
              "id": "peer-empty-online",
              "name": "MacBook Air",
              "kind": null,
              "online": true,
              "terminals": []
            },
            {
              "id": "peer-minimal"
            }
          ]
        }
        """#
        struct Reply: Decodable { let peers: [RoomPeer] }
        let decoded = try JSONDecoder().decode(Reply.self, from: Data(json.utf8)).peers
        XCTAssertEqual(decoded.count, 4)

        XCTAssertEqual(decoded[0].id, "peer-studio")
        XCTAssertEqual(decoded[0].name, "Mac Studio")
        XCTAssertTrue(decoded[0].online)
        XCTAssertEqual(decoded[0].terminals.count, 2)
        XCTAssertEqual(decoded[0].terminals[0].name, "studio-claude")
        XCTAssertEqual(decoded[0].terminals[0].seatState, .busy)
        XCTAssertEqual(decoded[0].terminals[0].model, "claude-sonnet-4-6")

        // Empty name falls back to terminal id; empty model normalizes to nil.
        XCTAssertEqual(decoded[0].terminals[1].name, "t-2")
        XCTAssertEqual(decoded[0].terminals[1].seatState, .waiting)
        XCTAssertNil(decoded[0].terminals[1].model)

        XCTAssertFalse(decoded[1].online)
        XCTAssertEqual(decoded[1].kind, "mac")
        XCTAssertTrue(decoded[1].terminals.isEmpty)

        // Online peer with null kind and zero running terminals decodes cleanly.
        XCTAssertTrue(decoded[2].online)
        XCTAssertEqual(decoded[2].kind, "mac")
        XCTAssertTrue(decoded[2].terminals.isEmpty)

        // Missing optional fields decode gracefully.
        XCTAssertEqual(decoded[3].name, "peer-minimal")
        XCTAssertFalse(decoded[3].online)
        XCTAssertTrue(decoded[3].terminals.isEmpty)
    }

    func testPeerTerminalSeatStateMapping() {
        XCTAssertEqual(RoomPeerTerminal(id: "1", name: "a", harness: "agy", status: "working").seatState, .busy)
        XCTAssertEqual(RoomPeerTerminal(id: "1", name: "a", harness: "agy", status: "busy").seatState, .busy)
        XCTAssertEqual(RoomPeerTerminal(id: "1", name: "a", harness: "agy", status: "waiting").seatState, .waiting)
        XCTAssertEqual(RoomPeerTerminal(id: "1", name: "a", harness: "agy", status: "starting").seatState, .busy)
        XCTAssertEqual(RoomPeerTerminal(id: "1", name: "a", harness: "agy", status: "reconnecting").seatState, .reconnecting)
        XCTAssertEqual(RoomPeerTerminal(id: "1", name: "a", harness: "agy", status: "signed_out").seatState, .signedOut)
        XCTAssertEqual(RoomPeerTerminal(id: "1", name: "a", harness: "agy", status: "exited").seatState, .exited)
        XCTAssertEqual(RoomPeerTerminal(id: "1", name: "a", harness: "agy", status: "error").seatState, .error)
        XCTAssertEqual(RoomPeerTerminal(id: "1", name: "a", harness: "agy", status: "idle").seatState, .idle)
    }

    func testRoomPeersReturnsListOn200AndEmptyOn404() async throws {
        let ok = StubTransport { _ in
            (200, #"{"peers":[{"id":"p1","name":"Studio","kind":"mac","online":true,"terminals":[{"id":"t1","name":"api","harness":"agy","workdir":"/w","status":"idle","model":null}]}]}"#)
        }
        let peers = try await DaemonClient(port: 1, transport: ok).roomPeers()
        XCTAssertEqual(ok.requests.map { "\($0.httpMethod!) \($0.url!.path)" }, ["GET /rooms/peers"])
        XCTAssertEqual(peers.map(\.id), ["p1"])
        XCTAssertEqual(peers.first?.terminals.map(\.id), ["t1"])

        // Older or restricted daemon without /rooms/peers returns 404 / 403 -> silently treated as [].
        let old = StubTransport { _ in (404, #"{"error":"Not Found"}"#) }
        let empty = try await DaemonClient(port: 1, transport: old).roomPeers()
        XCTAssertEqual(empty, [])

        let denied = StubTransport { _ in (403, #"{"error":"Forbidden"}"#) }
        let emptyForbidden = try await DaemonClient(port: 1, transport: denied).roomPeers()
        XCTAssertEqual(emptyForbidden, [])

        // Server error still throws.
        let broken = StubTransport { _ in (500, #"{"error":"boom"}"#) }
        do {
            _ = try await DaemonClient(port: 1, transport: broken).roomPeers()
            XCTFail("Expected HTTP 500 to throw")
        } catch let DaemonError.http(status, _) {
            XCTAssertEqual(status, 500)
        }
    }

    func testSeatSendsNodeIdForRemoteAndOmitsCanAdd() async throws {
        let transport = StubTransport { _ in (201, #"{"ok":true}"#) }
        let client = DaemonClient(port: 1, transport: transport)

        try await client.seat(terminal: "t-local", in: "r1")
        try await client.seat(terminal: "t-admin", canAdd: true, in: "r1")
        try await client.seat(terminal: "t-remote", nodeId: "peer-studio", canAdd: true, in: "r1")
        try await client.seat(terminal: "t-ws", nodeId: "   ", in: "r1")

        XCTAssertEqual(transport.requests.count, 4)
        for req in transport.requests {
            XCTAssertEqual(req.httpMethod, "POST")
            XCTAssertEqual(req.url?.path, "/rooms/r1/seats")
        }

        let b0 = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(transport.requests[0].httpBody)) as? [String: Any])
        XCTAssertEqual(b0["terminal"] as? String, "t-local")
        XCTAssertNil(b0["nodeId"])
        XCTAssertNil(b0["canAdd"])

        let b1 = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(transport.requests[1].httpBody)) as? [String: Any])
        XCTAssertEqual(b1["terminal"] as? String, "t-admin")
        XCTAssertEqual(b1["canAdd"] as? Bool, true)
        XCTAssertNil(b1["nodeId"])

        let b2 = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(transport.requests[2].httpBody)) as? [String: Any])
        XCTAssertEqual(b2["terminal"] as? String, "t-remote")
        XCTAssertEqual(b2["nodeId"] as? String, "peer-studio")
        XCTAssertNil(b2["canAdd"], "remote seats cannot be granted admin")

        let b3 = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(transport.requests[3].httpBody)) as? [String: Any])
        XCTAssertEqual(b3["terminal"] as? String, "t-ws")
        XCTAssertNil(b3["nodeId"])

        // POST /rooms/:id/seats 404 must surface the error and NEVER retry without nodeId (#6152).
        let gone = StubTransport { _ in (404, #"{"error":"peer terminal disappeared"}"#) }
        do {
            try await DaemonClient(port: 1, transport: gone).seat(terminal: "t-gone", nodeId: "peer-studio", in: "r1")
            XCTFail("Expected 404 on remote seat to throw")
        } catch let DaemonError.http(status, _) {
            XCTAssertEqual(status, 404)
        }
        XCTAssertEqual(gone.requests.count, 1, "must not retry remote seat without nodeId")
    }

    func testRoomSeatDistinguishesLiveRemoteFromArchiveImportedAndLocal() throws {
        let remoteOnlineJSON = #"""
        {"handle":"studio-claude","kind":"session","terminal":"t-r1","joinedAt":1,"addedBy":"you","canAdd":false,"byAgent":false,"left":null,"muted":false,"state":"busy","from":"Mac Studio","kit":true,"card":{"agent":"claude-code","name":"studio-claude","cwd":"/Users/you/API","model":"claude-sonnet-4-6","node":"Mac Studio"}}
        """#
        let remoteOnline = try JSONDecoder().decode(RoomSeat.self, from: Data(remoteOnlineJSON.utf8))
        XCTAssertTrue(remoteOnline.isRemote)
        XCTAssertEqual(remoteOnline.remoteNodeName, "Mac Studio")
        XCTAssertFalse(remoteOnline.waitsForSession)
        XCTAssertEqual(remoteOnline.state, .busy)

        // Remote seat whose peer is offline and whose card is nil still falls back to `from`.
        let remoteOfflineJSON = #"""
        {"handle":"mini-codex","kind":"session","terminal":"t-r2","joinedAt":2,"addedBy":"you","canAdd":false,"byAgent":false,"left":null,"muted":false,"state":"offline","from":"Mac mini","kit":true,"card":null}
        """#
        let remoteOffline = try JSONDecoder().decode(RoomSeat.self, from: Data(remoteOfflineJSON.utf8))
        XCTAssertTrue(remoteOffline.isRemote)
        XCTAssertEqual(remoteOffline.remoteNodeName, "Mac mini")
        XCTAssertFalse(remoteOffline.waitsForSession)
        XCTAssertEqual(remoteOffline.state, .offline)

        // Archive-imported seat (`#328`): `from` is set, `terminal` is nil.
        let importedJSON = #"""
        {"handle":"carried","kind":"session","terminal":null,"joinedAt":3,"addedBy":"you","canAdd":false,"byAgent":false,"left":null,"muted":false,"state":"exited","from":"Old Mac","card":{"agent":"codex","name":"carried","cwd":"/w","node":"Old Mac"}}
        """#
        let imported = try JSONDecoder().decode(RoomSeat.self, from: Data(importedJSON.utf8))
        XCTAssertFalse(imported.isRemote)
        XCTAssertNil(imported.remoteNodeName)
        XCTAssertTrue(imported.waitsForSession)

        // Local seat: `from` is nil, `terminal` is set.
        let localJSON = #"""
        {"handle":"local-agy","kind":"session","terminal":"t-1","joinedAt":4,"addedBy":"you","canAdd":true,"byAgent":false,"left":null,"muted":false,"state":"idle","from":null,"kit":true,"card":{"agent":"agy","name":"local-agy","cwd":"/w","node":null}}
        """#
        let local = try JSONDecoder().decode(RoomSeat.self, from: Data(localJSON.utf8))
        XCTAssertFalse(local.isRemote)
        XCTAssertNil(local.remoteNodeName)
        XCTAssertFalse(local.waitsForSession)
    }
}
