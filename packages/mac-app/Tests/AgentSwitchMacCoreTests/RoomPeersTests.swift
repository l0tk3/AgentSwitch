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

    func testDecodesNodeIdOnSeatAttentionAndStageItem() throws {
        let seatJSON = #"""
        {"handle":"studio-claude","kind":"session","terminal":"t-r1","nodeId":"peer-studio","joinedAt":1,"addedBy":"you","canAdd":false,"byAgent":false,"left":null,"muted":false,"state":"idle","from":"Mac Studio","kit":true}
        """#
        let seat = try JSONDecoder().decode(RoomSeat.self, from: Data(seatJSON.utf8))
        XCTAssertEqual(seat.nodeId, "peer-studio")
        XCTAssertTrue(seat.isRemote)

        let attnJSON = #"""
        {"room":"r1","roomName":"Dev","kind":"permission","handle":"studio-claude","terminal":"t-r1","nodeId":"peer-studio","text":"","at":1000}
        """#
        let attn = try JSONDecoder().decode(RoomAttention.self, from: Data(attnJSON.utf8))
        XCTAssertEqual(attn.nodeId, "peer-studio")
        XCTAssertEqual(attn.terminal, "t-r1")

        let stageJSON = #"""
        {"id":"s1","kind":"tab","by":"you","at":1000,"title":"@studio · tab","handle":"studio-claude","terminal":"t-r1","nodeId":"peer-studio","tab":"tab-9","url":"https://example.com"}
        """#
        let stage = try JSONDecoder().decode(StageItem.self, from: Data(stageJSON.utf8))
        XCTAssertEqual(stage.nodeId, "peer-studio")
        XCTAssertEqual(stage.tab, "tab-9")
    }

    func testElsewhereSuppressesWaitingBusyAsksFailedCompactingWhilePreservingIdleSayBlocked() throws {
        let waitingElsewhereJSON = #"""
        {
          "handle":"elsewhere-wait","kind":"session","terminal":"t-r1","nodeId":"peer-studio","joinedAt":1,"addedBy":"you","canAdd":false,"byAgent":false,"left":null,"muted":false,
          "state":"waiting","elsewhere":true,"from":"Mac Studio","kit":true,
          "sayBlocked":"等你确认权限",
          "asks":{"title":"Trust folder?","options":["Yes","No"],"trust":true},
          "failed":{"at":500,"line":"502 Bad Gateway","session":"s1"}
        }
        """#
        let waiting = try JSONDecoder().decode(RoomSeat.self, from: Data(waitingElsewhereJSON.utf8))
        XCTAssertTrue(waiting.elsewhere)
        XCTAssertEqual(waiting.tone, .held, "waiting elsewhere must NOT show amber needsYou dot")
        XCTAssertEqual(waiting.stateSays, "Elsewhere")
        XCTAssertNil(waiting.waitingSays)
        XCTAssertNil(waiting.blockedSays)
        XCTAssertNil(waiting.visibleAsks)
        XCTAssertNil(waiting.visibleFailed)

        let busyElsewhereJSON = #"""
        {
          "handle":"elsewhere-busy","kind":"session","terminal":"t-r2","joinedAt":2,"addedBy":"you","canAdd":false,"byAgent":false,"left":null,"muted":false,
          "state":"busy","elsewhere":true,"compacting":true,"retrying":{"text":"rate limit","retryAt":null,"attempt":"1/3"}
        }
        """#
        let busy = try JSONDecoder().decode(RoomSeat.self, from: Data(busyElsewhereJSON.utf8))
        XCTAssertEqual(busy.tone, .held, "busy elsewhere must NOT show working spinner")
        XCTAssertEqual(busy.stateSays, "Elsewhere")
        XCTAssertFalse(busy.visibleCompacting)
        XCTAssertNil(busy.visibleRetrying)

        // Idle `sayBlocked` (unsent draft in terminal box) blocks EVERY room and must stay visible even when `elsewhere == true`.
        let idleDraftJSON = #"""
        {
          "handle":"idle-draft","kind":"session","terminal":"t-3","joinedAt":3,"addedBy":"you","canAdd":false,"byAgent":false,"left":null,"muted":false,
          "state":"idle","elsewhere":true,"sayBlocked":"输入框里有字"
        }
        """#
        let idleDraft = try JSONDecoder().decode(RoomSeat.self, from: Data(idleDraftJSON.utf8))
        XCTAssertTrue(idleDraft.sayHeld)
        XCTAssertEqual(idleDraft.tone, .needsYou)
        XCTAssertEqual(idleDraft.sayBlockedSays, "打不进去：输入框里有字")
        XCTAssertEqual(idleDraft.blockedSays, "打不进去：输入框里有字")
    }

    func testRemoteSeatProxyRoutesPayloadsAndETag304() async throws {
        let transport = StubTransport { req in
            let method = req.httpMethod ?? "GET"
            let path = req.url?.path ?? ""
            switch "\(method) \(path)" {
            case "GET /rooms/r1/seats/studio/terminal":
                return (200, #"{"terminal":{"id":"t-r1","harness":"claude-code","cwd":"/w","name":"studio","status":"idle","createdAt":1,"agentSessionId":"sess-9","profileId":"default","sets":true}}"#)
            case "GET /rooms/r1/seats/studio/record":
                if req.value(forHTTPHeaderField: "If-None-Match") == "\"v1\"" {
                    return (304, "")
                }
                return (200, #"{"session":{"id":"sess-9","harness":"claude-code","cwd":"/w","title":"studio","updatedAt":1},"rev":"1","items":[],"more":false,"cursor":0}"#)
            case "GET /rooms/r1/seats/studio/models":
                return (200, #"{"terminal":{"id":"t-r1","harness":"claude-code","cwd":"/w","name":"studio","status":"idle","createdAt":1,"agentSessionId":"sess-9","profileId":"default","sets":true},"models":{"claude-code":[{"id":"claude-sonnet-4-6","name":"Sonnet 4.6","efforts":["low","medium","high"]}]},"defaults":{},"efforts":{"claude-code":["low","medium","high"]},"effortDefaults":{},"daybreak":{},"profileModels":{}}"#)
            case "GET /rooms/r1/seats/studio/profiles":
                return (200, #"{"agents":{"claude-code":{"current":"default","creatable":true,"profiles":[{"id":"default","name":"Default","kind":"subscription","color":"blue"},{"id":"work","name":"Work","kind":"subscription","color":"mint"}]}}}"#)
            default:
                return (200, #"{"ok":true}"#)
            }
        }
        let client = DaemonClient(port: 1, transport: transport)

        let term = try await client.remoteSeatTerminal(room: "r1", handle: "studio")
        XCTAssertEqual(term.id, "t-r1")
        XCTAssertEqual(term.agentSessionId, "sess-9")

        let firstRec = try await client.remoteSeatRecord(room: "r1", handle: "studio", limit: 40, version: nil)
        XCTAssertNotNil(firstRec)
        let unchanged = try await client.remoteSeatRecord(room: "r1", handle: "studio", limit: 40, version: "\"v1\"")
        XCTAssertNil(unchanged, "304 Not Modified must return nil")
        XCTAssertEqual(transport.requests.filter { $0.url?.path == "/rooms/r1/seats/studio/record" }.count, 2)

        let models = try await client.remoteSeatModels(room: "r1", handle: "studio")
        XCTAssertEqual(models.models["claude-code"]?.map(\.id), ["claude-sonnet-4-6"])

        let profiles = try await client.remoteSeatProfiles(room: "r1", handle: "studio")
        XCTAssertEqual(profiles["claude-code"]?.profiles.map(\.id), ["default", "work"])

        try await client.setRemoteSeatModel(room: "r1", handle: "studio", model: "claude-opus-4-6")
        try await client.setRemoteSeatEffort(room: "r1", handle: "studio", effort: "high")
        try await client.remoteSeatContinueAs(room: "r1", handle: "studio", profile: "work", allowContextTransfer: true)

        let continueReq = try XCTUnwrap(transport.requests.first { $0.url?.path == "/rooms/r1/seats/studio/continue-as" })
        let continueBody = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(continueReq.httpBody)) as? [String: Any])
        XCTAssertEqual(continueBody["profile"] as? String, "work")
        XCTAssertEqual(continueBody["allowContextTransfer"] as? Bool, true)
        XCTAssertNil(continueBody["mode"], "remote continue-as must omit `mode` so Daemon inherits cleanly (#6229)")

        // SeatRetry routes remote seats through POST /rooms/:id/seats/:handle/retry and skips elsewhere seats.
        let remoteFailed = try JSONDecoder().decode(RoomSeat.self, from: Data(#"""
        {"handle":"studio","kind":"session","terminal":"t-r1","nodeId":"peer-studio","joinedAt":1,"addedBy":"you","canAdd":false,"byAgent":false,"left":null,"muted":false,"state":"idle","from":"Mac Studio","failed":{"at":777,"line":"502","session":"sess-9"}}
        """#.utf8))
        let elsewhereFailed = try JSONDecoder().decode(RoomSeat.self, from: Data(#"""
        {"handle":"other","kind":"session","terminal":"t-r2","nodeId":"peer-studio","joinedAt":2,"addedBy":"you","canAdd":false,"byAgent":false,"left":null,"muted":false,"state":"idle","elsewhere":true,"from":"Mac Studio","failed":{"at":888,"line":"502","session":"sess-2"}}
        """#.utf8))
        let msg = await SeatRetry.run([remoteFailed, elsewhereFailed], room: "r1", client: client)
        XCTAssertNil(msg)
        let retryPaths = transport.requests.filter { $0.httpMethod == "POST" && ($0.url?.path.hasSuffix("/retry") == true) }.map { $0.url!.path }
        XCTAssertEqual(retryPaths, ["/rooms/r1/seats/studio/retry"], "remote retry must hit room proxy and skip elsewhere seat")
    }

    func testStageTabStreamConnectsToRoomStageStreamRoute() async throws {
        let chunks = [
            Data("event: title\ndata: {\"title\":\"Remote Tab\"}\n\n".utf8),
            Data("event: closed\ndata: {\"reason\":\"closed\"}\n\n".utf8),
        ]
        let transport = DispatchFakeTransport.streaming({ _, _ in (200, chunks, nil) })
        let client = DaemonClient(port: 4811, transport: transport)
        let fast = DispatchReconnectPolicy(initial: .milliseconds(1), maximum: .milliseconds(1), idleTimeout: 5)
        var events: [String] = []
        for try await ev in client.stageTabStream(room: "r1", itemId: "s-remote", options: BrowserStreamOptions(fps: 6, maxWidth: 1400), policy: fast) {
            switch ev {
            case .title(let t): events.append("title:\(t)")
            case .closed: events.append("closed")
            default: break
            }
        }
        XCTAssertEqual(events, ["title:Remote Tab", "closed"])
        let req = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(req.url?.path, "/rooms/r1/stage/s-remote/stream")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Accept"), "text/event-stream")
    }
}
