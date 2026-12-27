import XCTest
@testable import AgentSwitchKit

/// #1045: the faces under a room's name with what each is at, and who is answering now (as the Mac's #543).
final class RoomPresenceTests: XCTestCase {
    private func seat(_ json: String) throws -> RoomSeat { try JSONDecoder().decode(RoomSeat.self, from: Data(json.utf8)) }

    func testWhoIsAnswering() throws {
        let working = try seat(#"{"handle":"a","kind":"session","state":"busy"}"#)
        XCTAssertTrue(working.answering)
        XCTAssertEqual(working.dot, .spinner)
        XCTAssertFalse(try seat(#"{"handle":"b","kind":"session","state":"busy","elsewhere":true}"#).answering, "at another room's work")
        XCTAssertFalse(try seat(#"{"handle":"c","kind":"session","state":"busy","compacting":true}"#).answering)
        let retrying = try seat(#"{"handle":"d","kind":"session","state":"busy","retrying":{"attempt":2}}"#)
        XCTAssertFalse(retrying.answering)
        XCTAssertTrue(retrying.retrying)
        XCTAssertFalse(try seat(#"{"handle":"d2","kind":"session","state":"busy","retrying":null}"#).retrying)
        let failed = try seat(#"{"handle":"e","kind":"session","state":"idle","failed":{"at":1,"line":"429 rate limited"}}"#)
        XCTAssertEqual(failed.failedLine, "429 rate limited")
        XCTAssertEqual(failed.dot, .red)
        XCTAssertFalse(try seat(#"{"handle":"f","kind":"session","state":"busy","left":5}"#).answering, "gone from the room")
        XCTAssertFalse(try seat(#"{"handle":"you","kind":"user","state":"busy"}"#).answering)
        XCTAssertEqual(try seat(#"{"handle":"g","kind":"session","state":"waiting"}"#).dot, .amber)
        XCTAssertEqual(try seat(#"{"handle":"h","kind":"session","state":"idle","left":5}"#).dot, .ended)
    }

    func testTheStripAndTheTypingOfARoom() throws {
        let json = """
        {"room":{"id":"r","name":"n","paused":%@},"seats":[
          {"handle":"you","kind":"user"},
          {"handle":"idle1","kind":"session","state":"idle"},
          {"handle":"busy1","kind":"session","state":"busy"},
          {"handle":"asks","kind":"session","state":"waiting"},
          {"handle":"gone","kind":"session","state":"busy","left":3},
          {"handle":"busy2","kind":"session","state":"busy"}],"messages":[]}
        """
        let room = try JSONDecoder().decode(RoomDetail.self, from: Data(String(format: json, "false").utf8))
        XCTAssertEqual(room.strip.map(\.handle), ["asks", "busy1", "busy2", "idle1"])
        XCTAssertEqual(room.typing.map(\.handle), ["busy1", "busy2"])
        let paused = try JSONDecoder().decode(RoomDetail.self, from: Data(String(format: json, "true").utf8))
        XCTAssertEqual(paused.typing, [])
    }

    /// Under the room's name (user #3113, concept #2470): four faces, the rest as `+n`, then the one word that matters
    /// most — waiting (a failed one too), else at work, else how many.
    func testTheWordsUnderTheRoomsName() throws {
        func seats(_ states: [String]) throws -> [RoomSeat] {
            try states.enumerated().map { i, s in
                try seat(s == "failed" ? #"{"handle":"m\#(i)","kind":"session","state":"idle","failed":{"at":1,"line":"x"}}"#
                                       : #"{"handle":"m\#(i)","kind":"session","state":"\#(s)"}"#)
            }
        }
        XCTAssertEqual(RoomTitleMembers.words(try seats(["waiting", "busy", "idle"])), "1 个等你")
        XCTAssertEqual(RoomTitleMembers.words(try seats(["waiting", "failed", "busy", "busy", "idle", "idle"])), "+2 · 2 个等你")
        XCTAssertEqual(RoomTitleMembers.words(try seats(["busy", "busy", "idle"])), "2 个工作中")
        XCTAssertEqual(RoomTitleMembers.words(try seats(["idle", "idle", "idle", "idle"])), "4 位成员", "four: no +0")
        XCTAssertEqual(RoomTitleMembers.words(try seats(["idle", "idle", "idle", "idle", "idle"])), "+1 · 5 位成员")
        XCTAssertFalse(RoomTitleMembers.words(try seats(["waiting"])).contains("。"))
    }

    /// Lead #3321 (as the phone's review #3320): where the bar is narrow, the line under the room's name says less —
    /// the time short, then no `+n`, then a face fewer at a time — and never loses the pause nor the time.
    func testNarrowerTheLineLosesFacesAndWordsButNeitherThePauseNorTheTime() throws {
        func seats(_ states: [String]) throws -> [RoomSeat] {
            try states.enumerated().map { i, s in
                try seat(s == "failed" ? #"{"handle":"m\#(i)","kind":"session","state":"idle","failed":{"at":1,"line":"x"}}"#
                                       : #"{"handle":"m\#(i)","kind":"session","state":"\#(s)"}"#)
            }
        }
        typealias Way = RoomTitleLine.Way
        let six = try seats(["waiting", "failed", "busy", "busy", "idle", "idle"])
        let sixPaused = RoomTitleLine.ways(seats: six, sessions: 6, paused: true, life: "5 小时后解散", lifeShort: "5h后解散")
        XCTAssertEqual(sixPaused, [
            Way(faces: 4, text: "+2 · 2 个等你 · Paused · 5 小时后解散"),
            Way(faces: 4, text: "+2 · 2 个等你 · Paused · 5h后解散"),
            Way(faces: 4, text: "2 个等你 · Paused · 5h后解散"),
            Way(faces: 3, text: "2 个等你 · Paused · 5h后解散"),
            Way(faces: 2, text: "2 个等你 · Paused · 5h后解散"),
            Way(faces: 1, text: "2 个等你 · Paused · 5h后解散"),
            Way(faces: 1, text: "Paused · 5h后解散"),
            Way(faces: 0, text: "Paused · 5h后解散"),
            Way(faces: 0, text: "‖ 5h后解散"),
        ])
        // Neither paused nor dissolving: the one face and its word last; four or fewer, no `+n` to leave out.
        XCTAssertEqual(RoomTitleLine.ways(seats: try seats(["busy", "idle", "idle"]), sessions: 3, paused: false, life: nil, lifeShort: nil),
                       [Way(faces: 3, text: "1 个工作中"), Way(faces: 2, text: "1 个工作中"), Way(faces: 1, text: "1 个工作中")])
        // Only paused: nothing shorter to say of it.
        XCTAssertEqual(RoomTitleLine.ways(seats: try seats(["idle"]), sessions: 1, paused: true, life: nil, lifeShort: nil),
                       [Way(faces: 1, text: "1 位成员 · Paused"), Way(faces: 1, text: "Paused"), Way(faces: 0, text: "Paused"), Way(faces: 0, text: "‖")])
        // None seated: how many sessions, then without them.
        XCTAssertEqual(RoomTitleLine.ways(seats: [], sessions: 3, paused: false, life: "23 分钟后解散", lifeShort: "23m后解散"),
                       [Way(faces: 0, text: "3 Sessions · 23 分钟后解散"), Way(faces: 0, text: "3 Sessions · 23m后解散"), Way(faces: 0, text: "23m后解散")])
        XCTAssertEqual(RoomTitleLine.ways(seats: [], sessions: 1, paused: false, life: nil, lifeShort: nil), [Way(faces: 0, text: "1 Session")])
        // None seated and paused: the same last.
        XCTAssertEqual(RoomTitleLine.ways(seats: [], sessions: 3, paused: true, life: "23 分钟后解散", lifeShort: "23m后解散").last,
                       Way(faces: 0, text: "‖ 23m后解散"))
        // Every way keeps the pause and the time; the screen reader hears the widest.
        for way in sixPaused {
            XCTAssertTrue((way.text.contains("Paused") || way.text.hasPrefix("‖")) && way.text.contains("后解散"), "\(way)")
        }
        XCTAssertEqual(RoomTitleLine.spoken(seats: six, sessions: 6, paused: true, life: "5 小时后解散"), "+2 · 2 个等你 · Paused · 5 小时后解散")
        XCTAssertFalse(sixPaused.contains { $0.text.contains("。") })
    }

    func testTheLine() {
        XCTAssertNil(RoomTyping.line([]))
        XCTAssertEqual(RoomTyping.line(["a"]), "@a 正在输入…")
        XCTAssertEqual(RoomTyping.line(["a", "b", "c"]), "@a、@b、@c 都在输入…")
        XCTAssertEqual(RoomTyping.line(["a", "b", "c", "d"]), "@a、@b 等 4 人都在输入…")
    }

    /// Each face answering now is a button of its own, read as its member and what a tap does (lead #2443, review
    /// #2444) — not the line of all of them, as when the row was one element.
    func testEachFaceSaysWhoAndThatItOpensTheCard() {
        XCTAssertEqual(RoomTyping.face("alpha"), "@alpha 正在输入，查看成员详情")
        let faces = ["alpha", "beta"].map(RoomTyping.face)
        XCTAssertEqual(Set(faces).count, 2)
        XCTAssertTrue(faces[1].hasPrefix("@beta "))
        XCTAssertFalse(faces.contains(RoomTyping.line(["alpha", "beta"])!))
        XCTAssertFalse(faces[0].contains("。"))
    }

    func testATurnIsFromWhatItWasLastAsked() {
        let items = [RecordItem(id: "1", kind: .user, text: "first"), RecordItem(id: "2", kind: .answer, text: "a"),
                     RecordItem(id: "3", kind: .user, text: "second"), RecordItem(id: "4", kind: .work), RecordItem(id: "5", kind: .answer, text: "b")]
        XCTAssertEqual(RoomTurn.last(items).map(\.id), ["3", "4", "5"])
        let none = (1...8).map { RecordItem(id: "\($0)", kind: .answer) }
        XCTAssertEqual(RoomTurn.last(none).count, 8, "nothing asked in what was read: all of it")
        XCTAssertEqual(RoomTurn.last([]).count, 0)
    }

    func testOneTerminalIsRead() async throws {
        let transport = FakeTransport { req, _ in
            (json(["terminal": ["id": "t 1", "harness": "codex", "cwd": "/w", "mode": "manual", "name": "x", "customName": false, "status": "working",
                                "cols": 80, "rows": 24, "createdAt": 1, "lastOutputAt": 2, "agentSessionId": "s1", "forked": false, "permissions": []]]),
             httpResponse(req.url))
        }
        let api = AgentSwitchAPI(endpoints: FixedEndpoint(APIEndpoint(host: "192.168.1.5", port: 4713, kind: .lan)), transport: transport, token: "tok")
        let t = try await api.terminal("t 1")
        XCTAssertEqual(t.agentSessionId, "s1")
        XCTAssertEqual(t.status, .working)
        XCTAssertEqual(transport.requests.map { $0.url?.path }, ["/terminals/t 1"])
    }

    /// The session a turn failed in: said, said to be none, or not said at all (a service from before the route).
    func testAFailureSaysItsSession() throws {
        func seat(_ failed: String) throws -> RoomSeat {
            try JSONDecoder().decode(RoomSeat.self, from: Data(#"{"handle":"a","kind":"session","terminal":"t1","failed":\#(failed)}"#.utf8))
        }
        let said = try seat(#"{"at":7,"line":"529","session":"s1"}"#)
        XCTAssertEqual(said.failedSession, RoomSeat.FailedSession(id: "s1"))
        XCTAssertEqual(said.failedAt, 7)
        XCTAssertEqual(try seat(#"{"at":7,"line":"529","session":null}"#).failedSession, RoomSeat.FailedSession(id: nil))
        let old = try seat(#"{"at":7,"line":"529"}"#)
        XCTAssertNil(old.failedSession)
        XCTAssertEqual(old.failedLine, "529")
    }

    /// Retry goes by its own route, once, and each answer says whether anything went (lead #4311, #4335).
    func testRetryAsksTheServiceOnceAndSaysWhatBecameOfIt() async throws {
        func ask(_ status: Int, _ body: [String: Any], session: String? = "s1") async throws -> (RoomTurn.Retried, FakeTransport) {
            nonisolated(unsafe) let body = body
            let transport = FakeTransport { req, _ in (json(body), httpResponse(req.url, status: status)) }
            let api = AgentSwitchAPI(endpoints: FixedEndpoint(APIEndpoint(host: "192.168.1.5", port: 4713, kind: .lan)), transport: transport, token: "tok")
            let became = await api.retryFailedTurn(RoomTurn.Failure(terminal: "t1", session: session, at: 7))
            XCTAssertEqual(transport.requests.map { "\($0.httpMethod ?? "") \($0.url?.path ?? "")" }, ["POST /terminals/t1/retry"], "once, never /input")
            return (became, transport)
        }
        func sent(_ t: FakeTransport) throws -> NSDictionary {
            try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(t.requests.first?.httpBody)) as? NSDictionary)
        }
        let (ok, t) = try await ask(200, ["ok": true])
        XCTAssertEqual(ok, .sent)
        XCTAssertEqual(try sent(t), ["session": "s1", "failedAt": 7])
        let (none, t2) = try await ask(200, ["ok": true], session: nil)
        XCTAssertEqual(none, .sent)
        XCTAssertEqual(try sent(t2), ["session": NSNull(), "failedAt": 7])
        let changed = try await ask(409, ["error": "它已经接着做了", "code": "changed"]).0
        XCTAssertEqual(changed, .refused("没有重试：它已经接着做了"))
        let gone = try await ask(404, ["error": "no such terminal", "code": "gone"]).0
        XCTAssertEqual(gone, .refused(RoomTurn.gone))
        let old = try await ask(404, ["error": "not found"]).0
        XCTAssertEqual(old, .refused(RoomTurn.tooOld))
        for status in [500, 502, 504] {
            let lost = try await ask(status, ["error": "x", "code": "unknown"]).0
            XCTAssertEqual(lost, .unsure, "\(status)")
        }
    }

    /// No answer: it may have gone, unless it never left the phone.
    func testARetryWithNoAnswerMayHaveGone() async throws {
        func ask(_ error: APIError) async -> (RoomTurn.Retried, Int) {
            let transport = FakeTransport(handler: { _, _ in throw error })
            let api = AgentSwitchAPI(endpoints: FixedEndpoint(APIEndpoint(host: "192.168.1.5", port: 4713, kind: .lan)), transport: transport, token: "tok")
            return (await api.retryFailedTurn(RoomTurn.Failure(terminal: "t1", session: "s1", at: 7)), transport.requests.count)
        }
        let lost = await ask(.transport("timed out"))
        XCTAssertEqual(lost.0, .unsure)
        XCTAssertEqual(lost.1, 1, "not sent again by itself")
        guard case .refused = await ask(.unsent("refused")).0 else { return XCTFail("nothing left the phone") }
    }

    /// One question, then 45 steps (review #1205): the pages before are read until the question is there; a turn
    /// longer than the pages read says it is cut.
    func testALongTurnIsReadBackToItsQuestion() async throws {
        let transport = FakeTransport { req, _ in (json(Self.page(req.url)), httpResponse(req.url)) }
        let api = AgentSwitchAPI(endpoints: FixedEndpoint(APIEndpoint(host: "192.168.1.5", port: 4713, kind: .lan)), transport: transport, token: "tok")
        let whole = try await api.lastTurn(harness: "codex", session: "s1", pageSize: 20)
        XCTAssertEqual(whole.items.first?.id, "1")
        XCTAssertEqual(whole.items.count, 46)
        XCTAssertFalse(whole.cut)
        XCTAssertEqual(transport.requests.count, 3)
        XCTAssertTrue(whole.isOf(harness: "codex", session: "s1"))
        XCTAssertFalse(whole.isOf(harness: "codex", session: "s2"))

        // Read again with what was read before: the last page alone, the rest kept.
        let again = try await api.lastTurn(harness: "codex", session: "s1", previous: whole, pageSize: 20)
        XCTAssertEqual(again, whole)
        XCTAssertEqual(transport.requests.count, 4)
        // Joined, still within what one reading may hold (review #1225): past it, the oldest go and it says so.
        let small = try await api.lastTurn(harness: "codex", session: "s1", previous: whole, pageSize: 20, pages: 2)
        XCTAssertEqual(small.items.count, 40)
        XCTAssertEqual(small.items.last?.id, "46")
        XCTAssertTrue(small.cut)
        XCTAssertEqual(transport.requests.count, 5)
        // Not over another session's.
        let other = TurnRead(harness: "codex", session: "s0", items: whole.items, cut: false)
        _ = try await api.lastTurn(harness: "codex", session: "s1", previous: other, pageSize: 20)
        XCTAssertEqual(transport.requests.count, 8)

        let cut = try await api.lastTurn(harness: "codex", session: "s1", pageSize: 20, pages: 2)
        XCTAssertTrue(cut.cut)
        XCTAssertEqual(cut.items.first?.id, "7")
        XCTAssertEqual(cut.items.count, 40)
    }

    /// A member just seated, nothing said to it yet: its session has no record, which is no fault (lead #4445).
    func testASessionWithNothingSaidYetHasAnEmptyTurn() async throws {
        func turn(_ status: Int, _ words: String, previous: TurnRead? = nil) async throws -> TurnRead {
            let transport = FakeTransport { req, _ in (json(["error": words]), httpResponse(req.url, status: status)) }
            let api = AgentSwitchAPI(endpoints: FixedEndpoint(APIEndpoint(host: "192.168.1.5", port: 4713, kind: .lan)), transport: transport, token: "tok")
            return try await api.lastTurn(harness: "codex", session: "s1", previous: previous)
        }
        func fails(_ status: Int, _ words: String, previous: TurnRead? = nil, line: UInt = #line) async {
            do { _ = try await turn(status, words, previous: previous); XCTFail("said nothing of it", line: line) }
            catch { XCTAssertEqual(error as? APIError, .http(status: status, message: words), line: line) }
        }
        let none = try await turn(404, "no such session")
        XCTAssertEqual(none, TurnRead(harness: "codex", session: "s1", items: [], cut: false))
        let still = try await turn(404, "no such session", previous: none)
        XCTAssertEqual(still, none, "read again, still nothing said")
        let another = try await turn(404, "no such session", previous: TurnRead(harness: "codex", session: "s0", items: [RecordItem(id: "1", kind: .user)], cut: false))
        XCTAssertEqual(another, none, "what was read was of the session before")
        // Read before and gone since, and every other refusal, are said.
        await fails(404, "no such session", previous: TurnRead(harness: "codex", session: "s1", items: [RecordItem(id: "1", kind: .user)], cut: false))
        await fails(404, "not found")
        await fails(500, "no such session")

        // Something said to it: its turn.
        let transport = FakeTransport { req, _ in (json(Self.page(req.url)), httpResponse(req.url)) }
        let api = AgentSwitchAPI(endpoints: FixedEndpoint(APIEndpoint(host: "192.168.1.5", port: 4713, kind: .lan)), transport: transport, token: "tok")
        let said = try await api.lastTurn(harness: "codex", session: "s1", previous: none, pageSize: 20)
        XCTAssertEqual(said.items.count, 46)
    }

    /// A record of one question, then 45 steps, served a page at a time as the Mac does (`limit`, `before`).
    nonisolated(unsafe) private static let items: [[String: Any]] = [["id": "0", "type": "answer", "ts": 1, "text": "before"], ["id": "1", "type": "user", "ts": 2, "text": "go"]]
        + (2...46).map { ["id": "\($0)", "type": "answer", "ts": $0 + 1, "text": "step \($0)"] }

    private static func page(_ path: URL?) -> [String: Any] {
        let q = URLComponents(url: path!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let limit = Int(q.first { $0.name == "limit" }?.value ?? "") ?? 40
        let before = Int(q.first { $0.name == "before" }?.value ?? "") ?? items.count
        let start = max(0, before - limit)
        return ["session": ["harness": "codex", "id": "s1", "cwd": "/w", "title": "t", "lastText": "", "updatedAt": 1, "active": true],
                "items": Array(items[start..<before]), "more": start > 0, "cursor": start, "rev": "r"]
    }

    /// Two failures refused, the earlier one's answer last: each keeps its own reason (review #4401).
    func testARefusalStaysWithTheFailureItWasSaidOf() {
        var ledger = RetryLedger()
        func key(_ at: Int64) -> RetryLedger.Key { .init(mac: "mac-a", failure: RoomTurn.Failure(terminal: "t1", session: "s1", at: at)) }
        XCTAssertTrue(ledger.begin(key(7)))
        XCTAssertTrue(ledger.begin(key(9)))
        ledger.end(key(9), .refused("later"))
        ledger.end(key(7), .refused("earlier"))
        XCTAssertEqual(ledger.state(key(9)), .refused("later"))
        XCTAssertEqual(ledger.state(key(7)), .refused("earlier"))
        XCTAssertTrue(ledger.begin(key(9)), "nothing went: free to press again")
        XCTAssertEqual(ledger.state(key(9)), .sending)
    }

    func testARetryOnItsWayIsNotPressedAgainOnTheSameFailure() throws {
        var ledger = RetryLedger()
        let a = RetryLedger.Key(mac: "mac-a", failure: RoomTurn.Failure(terminal: "t1", session: "s1", at: 7))
        XCTAssertTrue(ledger.begin(a))
        XCTAssertFalse(ledger.begin(a), "on its way")
        ledger.end(a, .unsure)
        XCTAssertEqual(ledger.state(a), .unsure)
        XCTAssertTrue(ledger.begin(a), "ended: the service keeps the same failure from being taken twice")
        ledger.end(a, .unsure)
        XCTAssertTrue(ledger.begin(RetryLedger.Key(mac: "mac-a", failure: RoomTurn.Failure(terminal: "t1", session: "s1", at: 9))), "a later failure")
        XCTAssertTrue(ledger.begin(RetryLedger.Key(mac: "mac-b", failure: RoomTurn.Failure(terminal: "t1", session: "s1", at: 7))), "another Mac's")
        let b = RetryLedger.Key(mac: "mac-a", failure: RoomTurn.Failure(terminal: "t2", session: "s1", at: 7))
        XCTAssertTrue(ledger.begin(b))
        ledger.end(b, nil)
        XCTAssertNil(ledger.state(b))
        XCTAssertTrue(ledger.begin(b), "nothing went: free again")

        // Over once its member no longer has that failure (review #1243); one on its way, or another room's, stays.
        func seat(_ terminal: String, failedAt: Int64?) throws -> RoomSeat {
            let failed = failedAt.map { #","failed":{"at":\#($0),"line":"x"}"# } ?? ""
            return try JSONDecoder().decode(RoomSeat.self, from: Data(#"{"handle":"\#(terminal)","kind":"session","terminal":"\#(terminal)","state":"idle"\#(failed)}"#.utf8))
        }
        let t0 = ContinuousClock.now
        let ended = t0.advanced(by: .seconds(10))
        let later = ended.advanced(by: .seconds(1))
        ledger.end(a, .unsure, at: ended)
        let before = ledger.count
        // A reading asked before it ended says nothing of its end (review #1251): no failure, an earlier one.
        ledger.settle(mac: "mac-a", seats: [try seat("t1", failedAt: nil)], askedAt: t0)
        ledger.settle(mac: "mac-a", seats: [try seat("t1", failedAt: 6)], askedAt: t0)
        XCTAssertEqual(ledger.state(a), .unsure)
        // Asked after: the same failure, or an earlier one, is not its end.
        ledger.settle(mac: "mac-a", seats: [try seat("t1", failedAt: 7), try seat("t2", failedAt: nil)], askedAt: later)
        ledger.settle(mac: "mac-a", seats: [try seat("t1", failedAt: 6)], askedAt: later)
        XCTAssertEqual(ledger.state(a), .unsure, "still that failure")
        XCTAssertEqual(ledger.state(b), .sending, "on its way")
        ledger.end(b, .sent, at: ended)
        // Another Mac's room says nothing of this one's.
        ledger.settle(mac: "mac-b", seats: [try seat("t1", failedAt: nil)], askedAt: later)
        XCTAssertEqual(ledger.state(a), .unsure)
        // Cleared, or a later failure: over.
        ledger.settle(mac: "mac-a", seats: [try seat("t1", failedAt: nil), try seat("t2", failedAt: 9)], askedAt: later)
        XCTAssertNil(ledger.state(a))
        XCTAssertNil(ledger.state(b))
        XCTAssertEqual(ledger.count, before - 2)
    }

    /// What a waiting message waits for, in the Mac's words (lead #4533).
    func testAMessageThatWaitsSaysWhatFor() throws {
        func room(_ state: String, _ blocked: String, _ receipt: String) throws -> RoomDetail {
            try JSONDecoder().decode(RoomDetail.self, from: Data("""
            {"room":{"id":"r","name":"n","lastSeq":1},"seats":[{"handle":"you","kind":"user","joinedAt":1},
             {"handle":"web","kind":"session","joinedAt":1,"state":"\(state)","sayBlocked":\(blocked)}],
             "messages":[{"seq":1,"from":"you","to":["web"],"text":"x","at":1}],"receipts":{"1":{"web":"\(receipt)"}}}
            """.utf8))
        }
        func word(_ d: RoomDetail) -> String? { RoomReceiptLine.lines(d.messages[0], in: d).first?.word }

        let held = try room("idle", #""输入框里有字""#, "sent")
        let web = try XCTUnwrap(held.seat("web"))
        XCTAssertEqual(word(held), "打不进去：输入框里有字")
        XCTAssertTrue(web.sayHeld)
        XCTAssertEqual(web.mark, .amber)
        XCTAssertNil(web.waitingSays)
        XCTAssertEqual(web.dot, .ready, "not counted among those that wait for the user")

        let trying = try room("idle", #""正在尝试投递""#, "queued")
        XCTAssertEqual(word(trying), "正在尝试投递")
        XCTAssertEqual(trying.seat("web")?.mark, .ready, "nothing for the user")

        let rating = try room("waiting", #""agy 在请你打分""#, "queued")
        XCTAssertEqual(word(rating), "agy 在请你打分")
        XCTAssertEqual(rating.seat("web")?.waitingSays, "agy 在请你打分")

        // At work, nothing said, given already: as before.
        XCTAssertEqual(word(try room("busy", #""输入框里有字""#, "queued")), "Queued")
        XCTAssertEqual(word(try room("idle", "null", "sent")), "Sent")
        XCTAssertEqual(word(try room("idle", #""""#, "sent")), "Sent")
        XCTAssertEqual(word(try room("idle", #""输入框里有字""#, "delivered")), "Delivered")
    }

    /// `#6229`: multi-room `elsewhere` guard suppresses active `waiting`/`busy`/`failed`/`compacting` while preserving `idle` `sayBlocked`.
    func testElsewhereSuppressesWaitingBusyFailedAndPreservesIdleSayBlocked() throws {
        let waitingElsewhere = try seat(#"{"handle":"a","kind":"session","terminal":"t1","state":"waiting","elsewhere":true,"sayBlocked":"屏幕上有选项列表","failed":{"at":1,"line":"502"}}"#)
        XCTAssertTrue(waitingElsewhere.busyElsewhere)
        XCTAssertEqual(waitingElsewhere.dot, .held, "must not show amber waiting dot when elsewhere")
        XCTAssertEqual(waitingElsewhere.mark, .held, "must not show amber mark when elsewhere")
        XCTAssertNil(waitingElsewhere.waitingSays)
        XCTAssertNil(waitingElsewhere.blockedSays, "waiting sayBlocked suppressed when elsewhere")
        XCTAssertNil(waitingElsewhere.roomFailedLine)
        XCTAssertEqual(waitingElsewhere.statusWord(in: .classic), "在别的群忙")
        XCTAssertEqual(waitingElsewhere.statusWord(in: .pixel), "在别的群忙")

        let busyElsewhere = try seat(#"{"handle":"b","kind":"session","terminal":"t2","state":"busy","elsewhere":true,"compacting":true,"retrying":{"attempt":1}}"#)
        XCTAssertTrue(busyElsewhere.busyElsewhere)
        XCTAssertFalse(busyElsewhere.answering)
        XCTAssertFalse(busyElsewhere.roomCompacting)
        XCTAssertEqual(busyElsewhere.dot, .held, "must not show spinner when elsewhere")
        XCTAssertEqual(busyElsewhere.mark, .held)
        XCTAssertEqual(busyElsewhere.statusWord(in: .classic), "在别的群忙")

        // Title bar counts must NOT count elsewhere waiting/busy seats in "N 个等你" / "N 个工作中".
        let idle = try seat(#"{"handle":"c","kind":"session","terminal":"t3","state":"idle"}"#)
        XCTAssertEqual(RoomTitleMembers.word([waitingElsewhere, busyElsewhere, idle]), "3 位成员")
        XCTAssertEqual(RoomTitleMembers.words([waitingElsewhere, busyElsewhere, idle]), "3 位成员")

        // Preserves `idle` `sayBlocked` even when `elsewhere == true` (Daemon #6229).
        let idleBlockedElsewhere = try seat(#"{"handle":"d","kind":"session","terminal":"t4","state":"idle","elsewhere":true,"sayBlocked":"输入框里有字"}"#)
        XCTAssertFalse(idleBlockedElsewhere.busyElsewhere)
        XCTAssertTrue(idleBlockedElsewhere.sayHeld)
        XCTAssertEqual(idleBlockedElsewhere.mark, .amber)
        XCTAssertEqual(idleBlockedElsewhere.blockedSays, "打不进去：输入框里有字")
        XCTAssertEqual(idleBlockedElsewhere.statusWord(in: .classic), "Ready")
        XCTAssertEqual(idleBlockedElsewhere.statusWord(in: .pixel), "Idle")
    }

    /// `#6229`: `RetryLedger.settle` guards local keys with `!$0.isRemote` and isolates remote keys by peer node.
    func testRetryLedgerSettleDoesNotCollideLocalAndRemoteTerminalIds() throws {
        var ledger = RetryLedger()
        let localKey = RetryLedger.Key(mac: "mac-a", failure: RoomTurn.Failure(terminal: "t1", session: "s1", at: 10))
        let remoteKey = RetryLedger.Key(mac: "mac-a", failure: RoomTurn.Failure(terminal: "t1", session: "s1", at: 10), node: "peer-b")
        XCTAssertTrue(ledger.begin(localKey))
        XCTAssertTrue(ledger.begin(remoteKey))
        let t0 = ContinuousClock.now
        let ended = t0.advanced(by: .seconds(2))
        let later = ended.advanced(by: .seconds(1))
        ledger.end(localKey, .unsure, at: ended)
        ledger.end(remoteKey, .unsure, at: ended)

        // Room with only a remote seat sharing terminal id "t1" (no failure) must NOT settle localKey,
        // and MUST settle remoteKey.
        let remoteCleared = try seat(#"{"handle":"rem","kind":"session","terminal":"t1","from":"studio-mini","nodeId":"peer-b","state":"idle"}"#)
        XCTAssertTrue(remoteCleared.isRemote)
        ledger.settle(mac: "mac-a", seats: [remoteCleared], askedAt: later)
        XCTAssertEqual(ledger.state(localKey), .unsure, "remote seat with same terminal ID must not settle local retry")
        XCTAssertNil(ledger.state(remoteKey), "matching remote seat clearing failure settles remote retry")

        // Re-add remoteKey and verify a local seat sharing terminal id "t1" settles localKey but NOT remoteKey.
        XCTAssertTrue(ledger.begin(remoteKey))
        ledger.end(remoteKey, .sent, at: ended)
        let localCleared = try seat(#"{"handle":"loc","kind":"session","terminal":"t1","state":"idle"}"#)
        XCTAssertFalse(localCleared.isRemote)
        ledger.settle(mac: "mac-a", seats: [localCleared], askedAt: later)
        XCTAssertNil(ledger.state(localKey), "local seat settles local retry")
        XCTAssertEqual(ledger.state(remoteKey), .sent, "local seat must not settle remote retry")
    }

    /// `#6229`: remote seat Thinking (`terminal` + `record` with ETag/`304`) & Retry proxy routes.
    func testRemoteSeatTurnAndRetryProxyRoutes() async throws {
        let transport = FakeTransport { req, _ in
            let method = req.httpMethod ?? ""
            let path = req.url?.path ?? ""
            if method == "GET", path == "/rooms/r1/seats/rem/terminal" {
                return (json(["terminal": ["id": "rt-1", "harness": "codex", "cwd": "/srv/app", "mode": "auto", "name": "rem",
                                           "customName": false, "status": "idle", "cols": 80, "rows": 24, "createdAt": 1,
                                           "lastOutputAt": 2, "agentSessionId": "rs1", "forked": false, "permissions": []]]),
                        httpResponse(req.url))
            }
            if method == "GET", path == "/rooms/r1/seats/rem/record" {
                if req.value(forHTTPHeaderField: "If-None-Match") == "\"v1\"" {
                    let res = HTTPURLResponse(url: req.url!, statusCode: 304, httpVersion: nil, headerFields: ["ETag": "\"v1\""])!
                    return (Data(), res)
                }
                let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["ETag": "\"v1\""])!
                return (json(Self.page(req.url)), res)
            }
            if method == "POST", path == "/rooms/r1/seats/rem/retry" {
                return (json(["ok": true]), httpResponse(req.url))
            }
            return (json(["error": "unexpected \(method) \(path)"]), httpResponse(req.url, status: 500))
        }
        let api = AgentSwitchAPI(endpoints: FixedEndpoint(APIEndpoint(host: "192.168.1.5", port: 4713, kind: .lan)), transport: transport, token: "tok")

        // 1) Remote terminal
        let term = try await api.remoteSeatTerminal("rem", in: "r1")
        XCTAssertEqual(term.id, "rt-1")
        XCTAssertEqual(term.agentSessionId, "rs1")

        // 2) Remote turn with ETag -> 304 keeps previous turn without paginating again
        let first = try await api.remoteLastTurn(handle: "rem", room: "r1", harness: "codex", session: "rs1", pageSize: 20)
        XCTAssertEqual(first.turn.items.count, 46)
        XCTAssertEqual(first.etag, "\"v1\"")
        let callsAfterFirst = transport.requests.filter { $0.url?.path == "/rooms/r1/seats/rem/record" }.count

        let second = try await api.remoteLastTurn(handle: "rem", room: "r1", harness: "codex", session: "rs1", previous: first.turn, etag: first.etag, pageSize: 20)
        let recordReqs = transport.requests.filter { $0.url?.path == "/rooms/r1/seats/rem/record" }
        XCTAssertEqual(recordReqs.last?.value(forHTTPHeaderField: "If-None-Match"), "\"v1\"")
        XCTAssertEqual(second.turn, first.turn)
        XCTAssertEqual(second.etag, "\"v1\"")
        XCTAssertEqual(recordReqs.count, callsAfterFirst + 1, "304 reuses previous turn in a single request")

        // 3) Remote retry posts to /rooms/:id/seats/:handle/retry
        let retried = await api.retryRemoteFailedTurn("rem", in: "r1", failure: RoomTurn.Failure(terminal: "rt-1", session: "rs1", at: 42))
        XCTAssertEqual(retried, .sent)
        let retryReq = try XCTUnwrap(transport.requests.last)
        XCTAssertEqual(retryReq.url?.path, "/rooms/r1/seats/rem/retry")
        let retryBody = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(retryReq.httpBody)) as? NSDictionary)
        XCTAssertEqual(retryBody, ["session": "rs1", "failedAt": 42])
    }
}
