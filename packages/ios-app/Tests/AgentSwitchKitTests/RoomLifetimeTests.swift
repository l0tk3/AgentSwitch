import XCTest
@testable import AgentSwitchKit

/// One-tap Resume and a room's lifetime from the phone (dispatch-rooms/phones.md): the calls, what they send, what the
/// answers say, and the `x 后解散` words. Made-up rooms only.
final class RoomLifetimeTests: XCTestCase {
    private let lan = APIEndpoint(host: "192.168.1.5", port: 4713, kind: .lan)

    func testResumeAllAndCancelAreTheRoutesAndBodiesAsked() async throws {
        let transport = FakeTransport { req, _ in
            switch (req.httpMethod ?? "", req.url?.path ?? "") {
            case ("POST", "/rooms/r1/resume"):
                return (json(["resumed": ["mac-app"], "failed": [["handle": "web", "error": "它的会话记录找不到了"]]]), httpResponse(req.url, status: 200))
            case ("PATCH", "/rooms/r1"):
                return (json(["room": ["id": "r1", "name": "Demo", "topic": "", "paused": false, "createdAt": 1]]), httpResponse(req.url, status: 200))
            default: return (json(["error": "no"]), httpResponse(req.url, status: 404))
            }
        }
        let api = AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: transport, token: "tok")
        let done = try await api.resumeEnded(in: "r1")
        XCTAssertEqual(done, RoomResumed(resumed: ["mac-app"], failed: [.init(handle: "web", error: "它的会话记录找不到了")]))
        XCTAssertEqual(done.says, "@web：它的会话记录找不到了")
        XCTAssertNil(RoomResumed(resumed: ["a", "b"]).says, "all resumed: nothing to say")

        let room = try await api.cancelAutoDissolve("r1")
        XCTAssertNil(room.endsAt)
        let r = transport.requests
        XCTAssertEqual(r.map { "\($0.httpMethod ?? "") \($0.url?.path ?? "")" }, ["POST /rooms/r1/resume", "PATCH /rooms/r1"])
        let body = try XCTUnwrap(r[1].httpBody)
        XCTAssertEqual(String(decoding: body, as: UTF8.self), #"{"endsAt":null}"#, "the date taken away, nothing else")
    }

    func testAnOldServiceSaysItsOwnWords() async {
        let api = AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: FakeTransport { req, _ in
            (Data(#"{"error":"Unrecognized key: \"endsAt\""}"#.utf8), httpResponse(req.url, status: 400))
        }, token: "tok")
        do { _ = try await api.cancelAutoDissolve("r1"); XCTFail("400") } catch { XCTAssertEqual(error.localizedDescription, #"Unrecognized key: "endsAt""#) }
    }

    func testEndsAtInTheListAndTheRoomOrNotAtAll() throws {
        let list = try JSONDecoder().decode(RoomList.self, from: json(["rooms": [
            ["id": "a", "name": "A", "endsAt": 1_700_000_000_000],
            ["id": "b", "name": "B", "endsAt": 1_700_000_000_000.5],
            ["id": "c", "name": "C"],
            ["id": "d", "name": "D", "endsAt": NSNull()],
        ]]))
        XCTAssertEqual(list.rooms.map(\.endsAt), [1_700_000_000_000, 1_700_000_000_000, nil, nil])
        let detail = try JSONDecoder().decode(RoomDetail.self, from: json(["room": ["id": "a", "name": "A", "endsAt": 1_700_000_000_000], "seats": []]))
        XCTAssertEqual(detail.room.endsAt, 1_700_000_000_000)
        let none = try JSONDecoder().decode(RoomDetail.self, from: json(["room": ["id": "a", "name": "A"], "seats": []]))
        XCTAssertNil(none.room.endsAt, "no field: never dissolved on its own")
    }

    func testTheWordsOfWhenItEnds() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        func ends(in seconds: Double) -> String { RoomLifetime.says(endsAt: Int64((now.timeIntervalSince1970 + seconds) * 1000), now: now) }
        XCTAssertEqual(ends(in: 23 * 60), "23 分钟后解散")
        XCTAssertEqual(ends(in: 22 * 60 + 30), "23 分钟后解散", "rounded up, never less than there is")
        XCTAssertEqual(ends(in: 59 * 60 + 59), "60 分钟后解散")
        XCTAssertEqual(ends(in: 3600), "1 小时后解散")
        XCTAssertEqual(ends(in: 5 * 3600 - 120), "5 小时后解散")
        XCTAssertEqual(ends(in: 86_400), "1 天后解散")
        XCTAssertEqual(ends(in: 3 * 86_400 - 600), "3 天后解散")
        XCTAssertEqual(ends(in: 30), "即将解散")
        XCTAssertEqual(ends(in: -90), "即将解散", "past, until the service has dissolved it")
    }

    func testTheEndedAreTheSessionsSittingWithTheirSessionOver() {
        let d = RoomDetail(room: RoomInfo(id: "r", name: "R"), seats: [
            RoomSeat(handle: RoomSeat.you, isUser: true),
            RoomSeat(handle: "a", state: .exited),
            RoomSeat(handle: "b", state: .idle),
            RoomSeat(handle: "c", left: 5, state: .exited),
            RoomSeat(handle: "d", state: .exited),
        ])
        XCTAssertEqual(d.ended.map(\.handle), ["a", "d"])
    }
}
