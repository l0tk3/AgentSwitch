import XCTest
@testable import AgentSwitchKit

/// A room moved to another node from the phone (room-export/phones-brief.md, chatroom-v0 §13.5): `from` decoded, the
/// carried members kept out of the Resume banner, the three routes and what they send, and the sentence a move ends
/// with. Made-up rooms and nodes only.
final class RoomCarryTests: XCTestCase {
    private let lan = APIEndpoint(host: "192.168.1.5", port: 4713, kind: .lan)

    private func seat(_ handle: String, state: String, terminal: String?, from: String?) -> String {
        """
        {"handle":"\(handle)","kind":"session","terminal":\(terminal.map { "\"\($0)\"" } ?? "null"),"from":\(from.map { "\"\($0)\"" } ?? "null"),
         "joinedAt":1,"addedBy":"you","canAdd":false,"byAgent":false,"left":null,"state":"\(state)",
         "card":{"agent":"claude-code","name":"\(handle)","cwd":"/Users/me/demo","node":\(from.map { "\"\($0)\"" } ?? "null")}}
        """
    }

    func testFromIsDecodedAndCarriedMembersAreNotResumed() throws {
        let body = """
        {"room":{"id":"r1","name":"Demo","topic":"","paused":false,"createdAt":1},
         "seats":[{"handle":"you","kind":"user","terminal":null,"joinedAt":1,"addedBy":"you","canAdd":true,"byAgent":false,"left":null,"state":null,"card":null},
          \(seat("api", state: "exited", terminal: nil, from: "studio-mini")),
          \(seat("web", state: "exited", terminal: "t-web", from: nil)),
          \(seat("docs", state: "idle", terminal: "t-docs", from: "studio-mini"))],
         "messages":[]}
        """
        let detail = try JSONDecoder().decode(RoomDetail.self, from: Data(body.utf8))
        XCTAssertEqual(detail.seat("api")?.from, "studio-mini")
        XCTAssertNil(detail.seat("web")?.from)
        XCTAssertEqual(detail.carried.map(\.handle), ["api"], "a carried member that has taken a session here is one like any other")
        XCTAssertEqual(detail.ended.map(\.handle), ["web"], "nothing to resume for one brought from another node")
        XCTAssertEqual(RoomCarry.carriedSays(detail.seat("api")!), "跟着群从 studio-mini 搬来，这里还没有它的会话。")
        XCTAssertEqual(RoomCarry.carriedBanner(detail.carried), "@api 是跟着群从 studio-mini 搬来的，这里还没有会话：点头像，给它一个这个节点上的会话。")
        XCTAssertNil(RoomCarry.carriedBanner([]))
    }

    func testTheMoveSentence() {
        let room = RoomSummary(id: "r2", name: "接口联调", topic: "", paused: false, createdAt: 1)
        XCTAssertEqual(RoomCarry.imported(RoomImported(room: room, files: 3, missing: 0), at: "studio-mini"),
                       "已搬到 studio-mini：新群“接口联调”，带了 3 个文件。原来的成员保留名字和头像，还没有会话：点成员头像，给它换一个那个节点上的会话。这里的群保持原样。")
        XCTAssertEqual(RoomCarry.imported(RoomImported(room: room, files: 0, missing: 2), at: "studio-mini"),
                       "已搬到 studio-mini：新群“接口联调”。有 2 个附件在原节点上已经不在了。原来的成员保留名字和头像，还没有会话：点成员头像，给它换一个那个节点上的会话。这里的群保持原样。")
        XCTAssertEqual(RoomCarry.imported(RoomImported(room: room, files: 1, missing: 0), at: nil),
                       "已导入为新群“接口联调”，带了 1 个文件。原来的成员保留名字和头像，还没有会话：点成员头像，给它换一个这个节点上的会话。")
        XCTAssertEqual(RoomCarry.archiveName("a/b: c?"), "a b c.agentswitch-room.zip")
        XCTAssertEqual(RoomCarry.archiveName("///"), "room.agentswitch-room.zip")
    }

    func testExportImportAndTakeSeatAreTheRoutesAsked() async throws {
        let zip = Data([0x50, 0x4B, 0x03, 0x04, 1, 2, 3])
        let transport = FakeTransport { req, body in
            switch (req.httpMethod ?? "", req.url?.path ?? "") {
            case ("GET", "/rooms/r1/export"):
                return (zip, httpResponse(req.url, status: 200))
            case ("POST", "/rooms/import"):
                return (json(["room": ["id": "r9", "name": "Demo", "topic": "", "paused": false, "createdAt": 1], "files": 2, "missing": 1]), httpResponse(req.url, status: 201))
            case ("POST", "/rooms/r9/seats/api/terminal"):
                return (json(["seat": ["handle": "api", "kind": "session", "terminal": "t-new", "from": "studio-mini", "joinedAt": 1, "addedBy": "you",
                                       "canAdd": false, "byAgent": false, "state": "idle"]]), httpResponse(req.url, status: 200))
            default: return (json(["error": "no"]), httpResponse(req.url, status: 404))
            }
        }
        let api = AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: transport, token: "tok")
        let got = try await api.exportRoom("r1")
        XCTAssertEqual(got, zip)
        let done = try await api.importRoom(got)
        XCTAssertEqual(done.room.id, "r9")
        XCTAssertEqual(done.files, 2)
        XCTAssertEqual(done.missing, 1)
        let seat = try await api.takeSeat("api", terminal: "t-new", in: "r9")
        XCTAssertEqual(seat.terminal, "t-new")
        XCTAssertFalse(seat.carried, "a session of this node took it")

        let r = transport.requests
        XCTAssertEqual(r.map { "\($0.httpMethod ?? "") \($0.url?.path ?? "")" }, ["GET /rooms/r1/export", "POST /rooms/import", "POST /rooms/r9/seats/api/terminal"])
        XCTAssertEqual(r[1].value(forHTTPHeaderField: "Content-Type"), "application/octet-stream")
        XCTAssertEqual(r[1].httpBody, zip, "the archive's bytes as they came")
        let take = try XCTUnwrap(r[2].httpBody)
        XCTAssertEqual(String(decoding: take, as: UTF8.self), #"{"terminal":"t-new"}"#)
    }

    /// Pinned to the top (user #371): `pinnedAt` read, `{"pinned": …}` the only thing sent.
    func testPinnedIsReadAndSent() async throws {
        let list = try JSONDecoder().decode(RoomList.self, from: Data(#"""
        {"rooms":[{"id":"p1","name":"Pinned","topic":"","paused":false,"createdAt":1,"pinnedAt":1765400000000},
                  {"id":"p2","name":"Plain","topic":"","paused":false,"createdAt":2}]}
        """#.utf8))
        XCTAssertEqual(list.rooms.map(\.pinned), [true, false])
        XCTAssertEqual(list.rooms.first?.pinnedAt, 1_765_400_000_000)
        let transport = FakeTransport { req, _ in
            (json(["room": ["id": "p2", "name": "Plain", "topic": "", "paused": false, "createdAt": 2, "pinnedAt": 5]]), httpResponse(req.url, status: 200))
        }
        let api = AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: transport, token: "tok")
        let room = try await api.updateRoom("p2", pinned: true)
        XCTAssertTrue(room.pinned)
        _ = try await api.updateRoom("p2", pinned: false)
        let r = transport.requests
        XCTAssertEqual(r.map { "\($0.httpMethod ?? "") \($0.url?.path ?? "")" }, ["PATCH /rooms/p2", "PATCH /rooms/p2"])
        XCTAssertEqual(r.compactMap(\.httpBody).map { String(decoding: $0, as: UTF8.self) }, [#"{"pinned":true}"#, #"{"pinned":false}"#])
    }
}
