import XCTest
@testable import AgentSwitchKit

/// Clear Messages and several messages at once (user #4555, #4561; lead #4598, #4614).
@MainActor
final class RoomClearTests: XCTestCase {
    private func detail(_ text: String) throws -> RoomDetail { try JSONDecoder().decode(RoomDetail.self, from: Data(text.utf8)) }
    private func list(_ text: String) throws -> RoomList { try JSONDecoder().decode(RoomList.self, from: Data(text.utf8)) }

    private let room = """
    {"room":{"id":"r","name":"周末小组","lastSeq":9},
     "seats":[{"handle":"you","kind":"user"},{"handle":"web","kind":"session"},{"handle":"api","kind":"session"},{"handle":"old","kind":"session","left":5}],
     "messages":[{"seq":3,"from":"you","to":["web","api"],"text":"a"},{"seq":4,"from":"web","to":["you"],"text":"b"},{"seq":5,"from":"old","to":["you"],"text":"c"},{"seq":8,"from":"you","text":"d"}],
     "receipts":{"3":{"web":"delivered","api":"queued"},"8":{"web":"sent"}},"reads":{"5":["api"]},
     "topics":{"3":{"replies":1},"8":{"replies":2}},
     "tasks":[{"n":1,"title":"x","state":"done","topic":3},{"n":2,"title":"y","topic":8}]}
    """

    // MARK: what was cleared

    func testReadFromTheServiceAndLeftOutByAnOlderOne() throws {
        XCTAssertNil(try detail(room).room.cleared)
        XCTAssertEqual(try detail(#"{"room":{"id":"r","cleared":{"at":17,"seq":40}}}"#).room.cleared, RoomCleared(at: 17, seq: 40))
        XCTAssertEqual(try list(#"{"rooms":[{"id":"r","cleared":{"at":17,"seq":40}}]}"#).rooms[0].cleared?.seq, 40)
    }

    func testWhatWasSaidGoesAndTheRestStays() throws {
        let left = try detail(room).clearedUpTo(5)
        XCTAssertEqual(left.messages.map(\.seq), [8])
        XCTAssertEqual(Set(left.topics.keys), [8])
        XCTAssertEqual(Set(left.receipts.keys), [8])
        XCTAssertTrue(left.reads.isEmpty)
        XCTAssertEqual(left.seats.count, 4)
        XCTAssertEqual(left.tasks.map(\.topic), [nil, 8], "a done task stays on the board, with no topic to open")
        XCTAssertEqual(left.room.cleared?.seq, 5)
        XCTAssertEqual(left.clearedUpTo(2).room.cleared?.seq, 5, "never back to an earlier one")
    }

    func testAClearedNumberIsNoLink() {
        let known = RoomRefs.Known(last: 50, cleared: 40)
        XCTAssertFalse(known.has(40))
        XCTAssertTrue(known.has(41))
    }

    /// Lead #4614: an old answer is weighed against the clearing as known when it comes, not when it was asked for.
    func testAnOldReadBringsNothingBack() throws {
        var timeline = RoomTimeline(detail: try detail(room))
        timeline.putAbove([RoomMessage(seq: 1, from: "web", text: "above")])
        XCTAssertTrue(timeline.cleared(5))
        XCTAssertFalse(timeline.cleared(4), "an older clearing takes nothing back")
        XCTAssertEqual(timeline.shown.map(\.seq), [8])
        let old = try detail(room)
        XCTAssertTrue(timeline.isStale(old))
        timeline.show(old, came: old.messages)
        XCTAssertEqual(timeline.shown.map(\.seq), [8])
        XCTAssertEqual(Set(timeline.detail!.topics.keys), [8])
        XCTAssertEqual(timeline.putAbove([RoomMessage(seq: 2, from: "web", text: "late page")]), 0)
        XCTAssertTrue(timeline.notYetRead([RoomMessage(seq: 5, from: "you", text: "x")]).isEmpty)
    }

    func testTheRoomsBeginningIsWhereItWasCleared() throws {
        var timeline = RoomTimeline(detail: try detail(room))
        XCTAssertFalse(timeline.atStart)
        timeline.cleared(7)
        XCTAssertTrue(timeline.atStart)
        timeline.cleared(9)
        XCTAssertTrue(timeline.shown.isEmpty && timeline.atStart)
    }

    func testListsReadBeforeAClearingHoldNothingOfIt() throws {
        let clearings = RoomClearings()
        let old = try list(#"{"rooms":[{"id":"r","unread":3,"forYou":true,"last":{"seq":5,"from":"web","text":"旧话","at":1}},{"id":"s","unread":1,"last":{"seq":5,"from":"web","text":"别的群","at":1}}]}"#)
        clearings.note("r", 5)
        let (now, news) = clearings.take(old)
        XCTAssertTrue(news.isEmpty)
        XCTAssertNil(now.rooms[0].last)
        XCTAssertEqual(now.rooms.map(\.unread), [0, 1])
        XCTAssertFalse(now.rooms[0].forYou)
        // Said by the list of another device's clearing: news once.
        let told = try list(#"{"rooms":[{"id":"r","cleared":{"at":1,"seq":9}}]}"#)
        XCTAssertEqual(clearings.take(told).news, ["r"])
        XCTAssertEqual(clearings.take(told).news, [])
        XCTAssertEqual(clearings.upTo("r"), 9)

        let topics = [RoomFollowedTopic(room: "r", roomName: "", n: 9, title: ""), RoomFollowedTopic(room: "r", roomName: "", n: 12, title: ""), RoomFollowedTopic(room: "s", roomName: "", n: 2, title: "")]
        XCTAssertEqual(clearings.current(topics).map(\.n), [12, 2])
        let blocked = RoomAttentionItem(room: "r", roomName: "", kind: .blocked, task: 1, topic: 2)
        let items = clearings.current([RoomAttentionItem(room: "r", roomName: "", kind: .question, seq: 3), blocked, RoomAttentionItem(room: "r", roomName: "", kind: .question, seq: 10)])
        XCTAssertEqual(items.map(\.kind), [.blocked, .question], "a stuck topic waits still")
        XCTAssertNil(items[0].topic)
        XCTAssertEqual(items[0].id, blocked.id, "not told of anew")
    }

    // MARK: several at once

    func testWhoGoesBackAsTheServiceDecides() throws {
        let d = try detail(room)
        let by = Dictionary(uniqueKeysWithValues: d.messages.map { ($0.seq, $0) })
        XCTAssertEqual(RoomPicks.takenBack(d, [by[3]!]), ["web"], "one still on its way to `api` is withdrawn")
        XCTAssertEqual(RoomPicks.takenBack(d, [by[4]!, by[5]!]), ["web", "api"], "its sender; one that read it by itself; not one that left")
        XCTAssertEqual(RoomPicks.takenBack(d, [by[8]!, by[3]!.asDeleted()]), [])
        XCTAssertTrue(RoomPicks.asks(.recall, count: 2, back: ["web", "api"]).contains("@web、@api"))
    }

    /// Lead #4614: the user's own that names nobody, read by a member with room_read, alone and among several.
    func testOneThatNamesNobodyIsRecalledWhenAMemberReadIt() throws {
        let read = try detail(room.replacingOccurrences(of: #""reads":{"5":["api"]}"#, with: #""reads":{"8":["web"]}"#))
        let m = read.messages.last!
        XCTAssertFalse(m.recallable)
        XCTAssertTrue(RoomPicks.offers(.recall, [m], in: read))
        XCTAssertFalse(RoomPicks.offers(.recall, [m], in: try detail(room)), "nobody read it")
        let call = MacCall(api(Mac()), turn: MacTurn())
        XCTAssertEqual(RoomAsking([m], kind: nil, in: read, clearedUpTo: nil, call: call)?.offers, [.delete, .recall])
        XCTAssertEqual(RoomAsking([m], kind: .recall, in: read, clearedUpTo: nil, call: call)?.back, ["web"])
        XCTAssertNil(RoomAsking([m.asDeleted()], kind: nil, in: read, clearedUpTo: nil, call: call))
    }

    /// Local `agy` seats can rewind in place (`#6813`, `#7037`), while `grok` and cross-node remote seats are excluded (`7ef5e052`).
    func testRecallAllowsLocalAgyAndExcludesGrokAndRemoteSeats() throws {
        let mixedRoom = """
        {"room":{"id":"r","name":"Mixed Room","lastSeq":5},
         "seats":[
           {"handle":"you","kind":"user"},
           {"handle":"a1","kind":"session","terminal":"t-a1","card":{"agent":"agy","cwd":"/w"}},
           {"handle":"g1","kind":"session","terminal":"t-g1","card":{"agent":"grok","cwd":"/w"}},
           {"handle":"a-remote","kind":"session","terminal":"t-r","nodeId":"peer-b","from":"Mac B","card":{"agent":"agy","cwd":"/w","node":"Mac B"}}
         ],
         "messages":[
           {"seq":1,"from":"you","to":["a1"],"text":"hi local agy"},
           {"seq":2,"from":"you","to":["g1"],"text":"hi grok"},
           {"seq":3,"from":"you","to":["a-remote"],"text":"hi remote agy"},
           {"seq":4,"from":"you","to":["a1","g1","a-remote"],"text":"hi all"},
           {"seq":5,"from":"you","text":"read only by local agy"}
         ],
         "receipts":{"1":{"a1":"delivered"},"2":{"g1":"delivered"},"3":{"a-remote":"delivered"},"4":{"a1":"delivered","g1":"delivered","a-remote":"delivered"}},
         "reads":{"5":["a1"]}}
        """
        let d = try detail(mixedRoom)
        let by = Dictionary(uniqueKeysWithValues: d.messages.map { ($0.seq, $0) })
        let a1 = try XCTUnwrap(d.seat("a1"))
        let g1 = try XCTUnwrap(d.seat("g1"))
        let aRemote = try XCTUnwrap(d.seat("a-remote"))

        XCTAssertTrue(RoomPicks.canRewind(a1))
        XCTAssertFalse(RoomPicks.canRewind(g1))
        XCTAssertTrue(aRemote.isRemote)
        XCTAssertFalse(RoomPicks.canRewind(aRemote))

        // Local agy: rewindable and included in takenBack + recall offers
        XCTAssertEqual(RoomPicks.takenBack(d, [by[1]!]), ["a1"])
        XCTAssertTrue(RoomPicks.offers(.recall, [by[1]!], in: d))
        XCTAssertEqual(RoomPicks.takenBack(d, [by[5]!]), ["a1"])
        XCTAssertTrue(RoomPicks.offers(.recall, [by[5]!], in: d))

        // Grok alone & remote agy alone: excluded from rewind
        XCTAssertEqual(RoomPicks.takenBack(d, [by[2]!]), [])
        XCTAssertFalse(RoomPicks.offers(.recall, [by[2]!], in: d))
        XCTAssertEqual(RoomPicks.takenBack(d, [by[3]!]), [])
        XCTAssertFalse(RoomPicks.offers(.recall, [by[3]!], in: d))

        // Mixed local agy + grok + remote agy: rewinds ONLY local agy
        XCTAssertEqual(RoomPicks.takenBack(d, [by[4]!]), ["a1"])
        XCTAssertTrue(RoomPicks.offers(.recall, [by[4]!], in: d))
        let call = MacCall(api(Mac()), turn: MacTurn())
        let askMixed = try XCTUnwrap(RoomAsking([by[4]!], kind: nil, in: d, clearedUpTo: nil, call: call))
        XCTAssertEqual(askMixed.offers, [.delete, .tell, .recall])
        XCTAssertEqual(askMixed.back, ["a1"])
        XCTAssertTrue(askMixed.says.contains("@a1"))
        XCTAssertFalse(askMixed.says.contains("@g1"))
        XCTAssertFalse(askMixed.says.contains("@a-remote"))

        // Room with only grok + remote agy: unseen recall is also excluded
        let nonRewindableRoom = """
        {"room":{"id":"r2","name":"Remote & Grok Only","lastSeq":2},
         "seats":[
           {"handle":"you","kind":"user"},
           {"handle":"g1","kind":"session","terminal":"t-g1","card":{"agent":"grok","cwd":"/w"}},
           {"handle":"a-remote","kind":"session","terminal":"t-r","nodeId":"peer-b","from":"Mac B","card":{"agent":"agy","cwd":"/w","node":"Mac B"}}
         ],
         "messages":[{"seq":1,"from":"you","to":["g1","a-remote"],"text":"hi"}]}
        """
        let d2 = try detail(nonRewindableRoom)
        XCTAssertFalse(RoomPicks.offers(.recall, d2.messages, unseen: 5, in: d2), "no local rewindable seat in room")
        XCTAssertEqual(RoomAsking([by[2]!], kind: nil, in: d, clearedUpTo: nil, call: call)?.offers, [.delete, .tell])
        XCTAssertEqual(RoomAsking([by[3]!], kind: nil, in: d, clearedUpTo: nil, call: call)?.offers, [.delete, .tell])
    }

    func testNoMoreThanTheServiceTakesAndNoneThatAreGone() {
        var shown = (1...202).map { RoomMessage(seq: $0, from: "web", text: "m") }
        var picks = RoomPicks(1)
        for n in 2...200 { XCTAssertTrue(picks.toggle(n, in: shown)) }
        XCTAssertFalse(picks.toggle(201, in: shown))
        shown[0] = shown[0].asDeleted()
        XCTAssertEqual(picks.live(in: shown).count, 199)
        XCTAssertTrue(picks.toggle(201, in: shown), "one gone since is not counted")
        XCTAssertEqual(picks.clearedUpTo(200)?.seqs, [201])
        XCTAssertNil(picks.clearedUpTo(201))
    }

    /// Lead #4614: only who could not go back and why; one that only sent it is told nothing by the service.
    func testWhatARecallCameToPromisesNothing() {
        let says = RoomRecalled(back: ["api"], missed: [RoomRecallMiss(handle: "web", why: "没有记录")]).says
        XCTAssertEqual(says, "已退回：@api\n这些成员没能退回：@web：没有记录")
        XCTAssertNil(RoomRecalled().says)
    }

    func testAnOlderServiceIsToldFromARefusalAndFromNoAnswer() {
        let old = "没有清空：这个群所在那台 Mac 的服务版本较旧，请先更新"
        XCTAssertEqual(RoomDeedKind.clear.why(APIError.http(status: 404, message: "")), old)
        XCTAssertEqual(RoomDeedKind.clear.why(APIError.http(status: 404, message: "not found")), old)
        XCTAssertEqual(RoomDeedKind.clear.why(APIError.http(status: 409, message: "正在退回，等它完成再试")), "没有清空：正在退回，等它完成再试")
        XCTAssertEqual(RoomDeedKind.delete.why(APIError.http(status: 404, message: "没有 #4 这条消息")), "没有删除：没有 #4 这条消息")
        XCTAssertTrue(RoomDeedKind.recall.why(APIError.transport("timeout")).contains("没有收到确认"))
        XCTAssertTrue(RoomDeedKind.clear.why(APIError.http(status: 502, message: "node")).contains("没有收到确认"))
        XCTAssertFalse(RoomDeedKind.recall.why(APIError.unsent("refused")).contains("没有收到确认"))
    }

    // MARK: asked of the Mac

    /// Answers each write once let go.
    private final class Mac: @unchecked Sendable {
        private let lock = NSLock()
        private var waiting: [CheckedContinuation<(Int, String), Never>] = []
        private var asked: [String] = []
        var writes: [String] { lock.withLock { asked } }
        var held: Int { lock.withLock { waiting.count } }

        func answer(_ request: URLRequest) async -> (Data, HTTPURLResponse) {
            let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let seqs = (body?["seqs"] as? [Int]).map { " \($0)" } ?? ""
            let flags = ["tell", "rewind"].filter { body?[$0] as? Bool == true }.map { " " + $0 }.joined()
            let after = (body?["after"] as? Int).map { " after \($0)" } ?? ""
            let line = "\(request.httpMethod ?? "") \(request.url?.path ?? "")" + (request.url?.query.map { "?" + $0 } ?? "") + seqs + flags + after
            let (status, text) = await withCheckedContinuation { c in lock.withLock { asked.append(line); waiting.append(c) } }
            return (Data(text.utf8), httpResponse(request.url, status: status))
        }

        func letGo(_ status: Int = 200, _ text: String = #"{"ok":true}"#) {
            lock.withLock { waiting.removeFirst() }.resume(returning: (status, text))
        }
    }

    private func api(_ mac: Mac) -> AgentSwitchAPI {
        AgentSwitchAPI(endpoints: FixedEndpoint(APIEndpoint(host: "192.168.1.5", port: 4713, kind: .lan)), transport: HeldTransport(mac: mac), token: "t")
    }

    private struct HeldTransport: HTTPTransport {
        let mac: Mac
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) { await mac.answer(request) }
        func stream(_ request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) { throw APIError.unreachable }
    }

    private func held(_ mac: Mac) async { for _ in 0..<2000 where mac.held == 0 { try? await Task.sleep(for: .milliseconds(1)) } }

    func testOneAtATimeInARoomAndOnlyItsHolderLetsGo() async {
        let mac = Mac(), turn = MacTurn(), call = MacCall(api(mac), turn: turn)
        var cleared: [String] = []
        let deeds = RoomDeeds { cleared.append("\($0) \($1.seq)") }
        let recall = deeds.start(.recall, in: "r", [3, 4], call: call)
        await held(mac)
        XCTAssertNil(deeds.start(.delete, in: "r", [3], call: call))
        XCTAssertNil(deeds.start(.clear, in: "r", call: call), "nor cleared while a recall goes on")
        XCTAssertTrue(deeds.running("r"))
        mac.letGo(200, #"{"reached":[],"withdrawn":[],"rewound":[{"handle":"web","ok":true}]}"#)
        await recall?.value
        XCTAssertEqual(mac.writes, ["POST /rooms/r/messages/delete [3, 4] rewind"], "asked once")
        XCTAssertEqual(deeds.of("r")?.says, "已退回：@web")
        XCTAssertEqual(deeds.of("r")?.done, true)
        deeds.putAway("r")
        XCTAssertNil(deeds.of("r")?.says)

        // The clearing's own answer says up to where, whatever becomes of the next read.
        let clear = deeds.start(.clear, in: "r", call: call)
        await held(mac)
        mac.letGo(200, #"{"ok":true,"cleared":{"at":1,"seq":9}}"#)
        await clear?.value
        XCTAssertEqual(cleared, ["r 9"])

        // Refused: said, not asked again.
        let one = deeds.start(.tell, in: "r", [12], call: call)
        await held(mac)
        mac.letGo(409, #"{"error":"正在退回，等它完成再试"}"#)
        await one?.value
        XCTAssertEqual(deeds.of("r")?.says, "没有删除：正在退回，等它完成再试")
        XCTAssertEqual(deeds.of("r")?.failed, true)
        XCTAssertEqual(mac.writes.count, 3)
        XCTAssertEqual(mac.writes.last, "DELETE /rooms/r/messages/12?tell=1", "one alone goes the old way")
    }

    /// Lead #4598, #4614: a Mac chosen meanwhile is asked nothing, and nothing the first answers is that one's.
    func testAnotherMacsRoomOfTheSameNumberIsLeftAlone() async {
        let a = Mac(), b = Mac(), turn = MacTurn(), callA = MacCall(api(a), turn: turn)
        var cleared: [String] = []
        let deeds = RoomDeeds { cleared.append("\($0) \($1.seq)") }
        let clear = deeds.start(.clear, in: "r", call: callA)
        await held(a)
        turn.next(); deeds.reset()
        XCTAssertNil(deeds.start(.clear, in: "r", call: callA), "a box opened on the Mac before sends nothing")
        let onB = deeds.start(.delete, in: "r", [1, 2], call: MacCall(api(b), turn: turn))
        await held(b)
        a.letGo(200, #"{"cleared":{"at":1,"seq":100}}"#)
        await clear?.value
        XCTAssertTrue(cleared.isEmpty)
        XCTAssertTrue(deeds.running("r"), "B's goes on")
        b.letGo()
        await onB?.value
        XCTAssertEqual(deeds.of("r")?.done, true)
        XCTAssertEqual(a.writes, ["POST /rooms/r/clear after 0"])
    }

    /// Lead #4640: cleared elsewhere since the box opened: nothing went, what that took goes here too, not asked again.
    func testAClearingRefusedForAnotherSinceIsTakenAndNotSentAgain() async {
        let mac = Mac(), call = MacCall(api(mac), turn: MacTurn())
        var cleared: [String] = []
        let deeds = RoomDeeds { cleared.append("\($0) \($1.seq)") }
        let clear = deeds.start(.clear, in: "r", after: 5, call: call)
        await held(mac)
        mac.letGo(409, #"{"error":"这个群刚刚已经清空过，没有再清","cleared":{"at":2,"seq":9}}"#)
        await clear?.value
        XCTAssertEqual(mac.writes, ["POST /rooms/r/clear after 5"])
        XCTAssertEqual(cleared, ["r 9"])
        XCTAssertEqual(deeds.of("r")?.failed, true)
        XCTAssertEqual(deeds.of("r")?.says, "没有清空：这个群刚刚已经清空过，没有再清")
        // Another refusal is no clearing.
        let again = deeds.start(.clear, in: "r", after: 9, call: call)
        await held(mac)
        mac.letGo(409, #"{"error":"正在退回，等它完成再试"}"#)
        await again?.value
        XCTAssertEqual(cleared, ["r 9"])
        // Review #4661: `cleared` counts in a clearing's own 409 only.
        for (kind, status) in [(RoomDeedKind.clear, 500), (.clear, 400), (.delete, 409)] {
            let other = deeds.start(kind, in: "r", [11, 12], after: 9, call: call)
            await held(mac)
            mac.letGo(status, #"{"error":"x","cleared":{"at":3,"seq":20}}"#)
            await other?.value
            XCTAssertEqual(cleared, ["r 9"], "\(kind) \(status)")
        }
    }

    /// Review #4633, #4638: a yes is to what the box was opened on.
    func testAYesStandsOnlyForWhatWasAsked() throws {
        let turn = MacTurn(), call = MacCall(api(Mac()), turn: turn), d = try detail(room)
        let clear = RoomAsking(clear: "r", clearedUpTo: nil, call: call)
        XCTAssertTrue(clear.stands(clearedUpTo: nil, chosen: []))
        XCTAssertFalse(clear.stands(clearedUpTo: 9, chosen: []))
        let two = Array(d.messages.suffix(2))
        let several = try XCTUnwrap(RoomAsking(two, kind: .delete, in: d, clearedUpTo: 2, call: call))
        XCTAssertTrue(several.stands(clearedUpTo: 2, chosen: [5, 8]))
        XCTAssertFalse(several.stands(clearedUpTo: 2, chosen: [8]))
        XCTAssertFalse(several.stands(clearedUpTo: 5, chosen: [5, 8]))
        turn.next()
        XCTAssertFalse(several.stands(clearedUpTo: 2, chosen: [5, 8]))
        XCTAssertFalse(clear.stands(clearedUpTo: nil, chosen: []))
    }

    // MARK: on the phone

    /// Lead #4616: the copies kept are rid of it at once, and an answer read before does not bring it back.
    func testNothingClearedStaysOnTheDisk() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func onDisk() throws -> String {
            try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).map { try String(contentsOf: $0, encoding: .utf8) }.joined()
        }
        let cache = ResponseCache(folder: folder)
        func rooms(_ last: Int) -> Data {
            Data(#"{"rooms":[{"id":"r","name":"周末小组","unread":2,"last":{"seq":\#(last),"from":"web","text":"SECRET\#(last)","at":1}},{"id":"s","last":{"seq":3,"from":"web","text":"OTHER","at":1}}]}"#.utf8)
        }
        let old = Data(#"{"room":{"id":"r"},"messages":[{"seq":3,"from":"web","text":"SECRET3"}]}"#.utf8)
        cache.save(rooms(4), for: ["rooms"]); cache.save(old, for: ["rooms", "r"]); cache.save(old, for: ["rooms", "s"])
        cache.cleared("r", upTo: 5)
        XCTAssertNil(cache.load(["rooms", "r"]))
        XCTAssertNotNil(cache.load(["rooms", "s"]), "another room's is its own")
        let kept = try JSONDecoder().decode(RoomList.self, from: try XCTUnwrap(cache.load(["rooms"])).data)
        XCTAssertNil(kept.rooms[0].last); XCTAssertEqual(kept.rooms[0].unread, 0)
        XCTAssertEqual(kept.rooms[0].name, "周末小组"); XCTAssertEqual(kept.rooms[1].last?.text, "OTHER")
        XCTAssertFalse(try onDisk().contains("SECRET4"))
        // Late, and after the app started anew; an older clearing changes nothing.
        let next = ResponseCache(folder: folder)
        next.cleared("r", upTo: 2)
        next.save(old, for: ["rooms", "r"]); next.save(rooms(5), for: ["rooms"])
        XCTAssertNil(next.load(["rooms", "r"]))
        XCTAssertFalse(try onDisk().contains("SECRET5"))
        // Read after it: kept.
        next.save(Data(#"{"room":{"id":"r","cleared":{"at":1,"seq":5}},"messages":[]}"#.utf8), for: ["rooms", "r"])
        next.save(rooms(6), for: ["rooms"])
        XCTAssertNotNil(next.load(["rooms", "r"]))
        XCTAssertTrue(try onDisk().contains("SECRET6"))
    }

    /// Review #4668: a Mac connected to again has a second cache on the same folder: two rooms cleared at once through
    /// the two are both remembered.
    func testTwoCachesOfOneFolderForgetNoClearing() throws {
        let old = Data(#"{"room":{"id":"r"},"messages":[{"seq":3,"from":"web","text":"SECRET","at":1}]}"#.utf8)
        for round in 0..<30 {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let caches = [ResponseCache(folder: folder), ResponseCache(folder: folder)]
            DispatchQueue.concurrentPerform(iterations: 40) { i in caches[i % 2].cleared("\(i % 2 == 0 ? "r" : "s")\(i / 2)", upTo: 5) }
            for i in 0..<20 {
                for room in ["r\(i)", "s\(i)"] {
                    caches[0].save(old, for: ["rooms", room])
                    XCTAssertNil(caches[1].load(["rooms", room]), "\(room), round \(round)")
                }
            }
        }
    }

    /// Review #4632: the followed topics are not kept, and what an app before kept goes.
    func testFollowedTopicsAreNotOnTheDisk() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        XCTAssertFalse(ResponseCache.keeps(["rooms", "topics"], query: []))
        ResponseCache(folder: folder).save(Data("{}".utf8), for: ["rooms", "topics"])
        XCTAssertNil(ResponseCache(folder: folder).load(["rooms", "topics"]))
    }

    func testOnlyItsOwnMacsNotificationsGo() {
        let a = String(repeating: "a", count: 64), b = String(repeating: "b", count: 64)
        let told: [AnyHashable: Any] = ["room": "r", "mac": a.uppercased(), "seq": 5]
        XCTAssertTrue(RoomClear.told(told, room: "r", upTo: 5, mac: a))
        XCTAssertFalse(RoomClear.told(told, room: "r", upTo: 4, mac: a))
        XCTAssertFalse(RoomClear.told(told, room: "s", upTo: 5, mac: a))
        XCTAssertFalse(RoomClear.told(told, room: "r", upTo: 5, mac: b))
        XCTAssertFalse(RoomClear.told(["room": "r", "seq": 5], room: "r", upTo: 5, mac: a), "one that names no Mac")
        XCTAssertFalse(RoomClear.told(["room": "r", "mac": "x", "seq": 5], room: "r", upTo: 5, mac: "y"), "nor one unreadable")
    }

    /// Review #4669: one on its way is weighed against the latest clearing of its own Mac's room.
    func testANoticeOnItsWayIsWeighedAgainstTheClearing() {
        let a = String(repeating: "a", count: 64), b = String(repeating: "b", count: 64), cleared = RoomNoticesCleared()
        func info(_ seq: Int, _ mac: String, _ room: String = "r") -> [AnyHashable: Any] { ["room": room, "mac": mac, "seq": seq] }
        XCTAssertFalse(cleared.took(info(3, a)))
        cleared.note("r", upTo: 5, mac: a); cleared.note("r", upTo: 2, mac: a)
        XCTAssertTrue(cleared.took(info(5, a.uppercased())))
        XCTAssertFalse(cleared.took(info(6, a)), "said after it")
        XCTAssertFalse(cleared.took(info(3, b)), "another Mac's room of the same number")
        XCTAssertFalse(cleared.took(info(3, a, "s")))
        XCTAssertFalse(cleared.took(["room": "r", "mac": a, "card": "web"]), "one of no message")
    }

    // MARK: what was still to go

    func testOnlyTheRefusalOfThatQuoteLetsGoOfIt() {
        XCTAssertTrue(RoomClear.refusesQuote(.http(status: 409, message: "你回复的 #3 已随群消息一起清空。请去掉引用，写明 @谁 再发。"), of: 3))
        XCTAssertFalse(RoomClear.refusesQuote(.http(status: 409, message: "你回复的 #13 已随群消息一起清空。"), of: 3))
        XCTAssertFalse(RoomClear.refusesQuote(.http(status: 409, message: "正在退回，等它完成再试"), of: 3))
        XCTAssertFalse(RoomClear.refusesQuote(.http(status: 502, message: "#3 已随群消息一起清空"), of: 3))
    }

    func testRepliesToClearedTopicsLeaveTheLineAndAQuoteGoneIsLeftOut() async throws {
        var sent: [RoomOutgoing] = []
        let box = RoomOutbox(send: { sent.append($0); throw APIError.http(status: 409, message: "你回复的 #3 已随群消息一起清空。请去掉引用，写明 @谁 再发。") })
        box.submit(RoomOutgoing(cid: "00000001", room: "r", text: "好", replyTo: 3))
        for _ in 0..<2000 where box.items.first?.state != .notSent { try await Task.sleep(for: .milliseconds(1)) }
        XCTAssertEqual(sent.count, 1, "not sent again by itself")
        XCTAssertEqual(box.items.first?.why, "你回复的 #3 已随群消息一起清空。请去掉引用，写明 @谁 再发。")
        XCTAssertNil(box.items.first?.replyTo, "let go of at once, before the room is read again")
        XCTAssertEqual(box.items.first?.canEdit, true)
        box.submit(RoomOutgoing(cid: "00000002", room: "r", text: "话题里", topic: 3))
        box.submit(RoomOutgoing(cid: "00000003", room: "s", text: "别的群", topic: 3))
        XCTAssertEqual(box.cleared("r", upTo: 5), 1)
        XCTAssertEqual(box.items.map(\.cid), ["00000001", "00000003"])
        box.retry("00000001")
        for _ in 0..<2000 where sent.last?.cid != "00000001" || sent.count < 2 { try await Task.sleep(for: .milliseconds(1)) }
        XCTAssertNil(sent.last { $0.cid == "00000001" }?.replyTo)
        box.reset()
    }
}
