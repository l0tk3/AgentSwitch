import XCTest
@testable import AgentSwitchMacCore

/// Several messages deleted or recalled together (user #4561).
final class RoomSelectionTests: XCTestCase {
    /// alpha said #2, to you and beta; #3 is yours, to alpha and beta, still on its way to beta; gamma read #2 itself;
    /// gone has left.
    private func room(_ more: String = "", deleted: Int? = nil, readFirst: Bool = false) throws -> Room {
        func seat(_ h: String, _ rest: String = #""left":null"#) -> String { #"{"handle":"\#(h)","kind":"session","terminal":"t-\#(h)","joinedAt":1,"addedBy":"you","canAdd":false,"byAgent":false,"muted":false,"state":"idle",\#(rest)}"# }
        func said(_ n: Int, _ from: String, _ to: String) -> String { #"{"seq":\#(n),"from":"\#(from)","to":[\#(to)],"text":"x","at":1\#(deleted == n ? #","deleted":{"at":2,"by":"you"}"# : "")}"# }
        let json = #"{"room":{"id":"r","name":"n","topic":"","paused":false,"lastSeq":4,"readSeq":4\#(more)},"seats":[\#([seat("alpha"), seat("beta"), seat("gamma"), seat("gone", #""left":5"#)].joined(separator: ","))],"messages":[\#([said(1, "you", ""), said(2, "alpha", #""you","beta","gone""#), said(3, "you", #""alpha","beta""#), said(4, "gone", #""you""#)].joined(separator: ","))],"receipts":{"3":{"alpha":"delivered","beta":"queued"}},"reads":{"\#(readFirst ? 1 : 2)":["gamma"]}}"#
        return try JSONDecoder().decode(Room.self, from: Data(json.utf8))
    }

    private func chosen(_ seqs: [Int], in room: Room) -> RoomSelection {
        var s = RoomSelection()
        for m in room.messages where seqs.contains(m.seq) { s.toggle(m) }
        return s
    }

    func testChosenAndNotAnyMore() throws {
        let r = try room()
        var s = chosen([3, 2], in: r)
        XCTAssertEqual(s.seqs, [2, 3])
        s.toggle(r.messages[1])
        XCTAssertEqual(s.seqs, [3])
        s.toggle(RoomMessage(seq: 9, from: "alpha", text: "", deleted: true))
        XCTAssertEqual(s.seqs, [3], "one deleted is not chosen")
        for n in 10..<400 { s.toggle(RoomMessage(seq: n, from: "alpha", text: "x")) }
        XCTAssertEqual(s.count, 200)
    }

    func testOnesDeletedOrClearedMeanwhileAreLeftOut() throws {
        var s = chosen([2, 3], in: try room())
        XCTAssertTrue(s.follow(try room(deleted: 2)))
        XCTAssertEqual(s.seqs, [3])
        // Cleared: none left, the choosing is over. The user's own last one let go is not that.
        let cleared = try room(#","cleared":{"at":1,"seq":3}"#)
        XCTAssertFalse(s.follow(cleared))
        XCTAssertEqual(s.seqs, [])
        XCTAssertTrue(s.follow(cleared))
    }

    func testWhoIsToldAndWhoGoesBack() throws {
        let r = try room()
        XCTAssertEqual(chosen([2, 3], in: r).reached(in: r), ["alpha", "beta"])
        XCTAssertEqual(chosen([3], in: r).reached(in: r), ["alpha"], "beta's is still on its way")
        XCTAssertEqual(chosen([2], in: r).goingBack(in: r), ["alpha", "beta", "gamma"], "who said it, was given it, read it; not one that left")
        XCTAssertEqual(chosen([1], in: r).goingBack(in: r), [])
        XCTAssertTrue(chosen([2], in: r).says(.rewind, in: r).contains("会退回的成员：@alpha @beta @gamma"))
        XCTAssertFalse(chosen([2], in: r).says(.delete, in: r).contains("@"))
    }

    func testTheWaysThereAre() throws {
        let r = try room()
        XCTAssertEqual(chosen([1], in: r).ways(in: r), [.delete])
        XCTAssertEqual(chosen([1, 3], in: r).ways(in: r), [.delete, .tell, .rewind])
        XCTAssertEqual(chosen([4], in: r).ways(in: r), [.delete, .rewind])
        // Yours to nobody, which gamma read by itself.
        let read = try room(readFirst: true)
        XCTAssertEqual(chosen([1], in: read).ways(in: read), [.delete, .rewind])
        XCTAssertEqual(chosen([1], in: read).goingBack(in: read), ["gamma"])
    }

    func testSentAsTheServiceTakesThem() async throws {
        let t = StubTransport { _ in (200, #"{"ok":true,"reached":["alpha","beta"],"withdrawn":[],"rewound":[{"handle":"alpha","ok":true,"terminal":"t2","again":[4]},{"handle":"beta","ok":false,"error":"找不到"}],"told":5}"#) }
        let api = DaemonClient(port: 4711, transport: t)
        let missed = try await api.deleteMessages([2, 3], .rewind, in: "r")
        XCTAssertEqual(missed.map(\.handle), ["beta"])
        XCTAssertEqual(missed.map(\.why), ["找不到"])
        _ = try await api.deleteMessages([2], .tell, in: "r")
        _ = try await api.deleteMessages([2], .delete, in: "r")
        XCTAssertEqual(Set(t.requests.map { "\($0.httpMethod ?? "") \($0.url?.path ?? "")" }), ["POST /rooms/r/messages/delete"])
        let bodies = try t.requests.map { try JSONSerialization.jsonObject(with: $0.httpBody ?? Data()) as! NSDictionary }
        XCTAssertEqual(bodies, [["seqs": [2, 3], "rewind": true], ["seqs": [2], "tell": true], ["seqs": [2]]])
        XCTAssertGreaterThan(t.requests[0].timeoutInterval, 300, "members go back one after another")
    }

    func testRefusals() async {
        func said(_ status: Int, _ body: String, _ way: RoomSelection.Way) async -> String {
            do { _ = try await DaemonClient(port: 4711, transport: StubTransport { _ in (status, body) }).deleteMessages([2], way, in: "r"); return "" } catch { return RoomSelection.why(error, way) }
        }
        let old = await said(404, "404 Not Found", .delete), busy = await said(409, #"{"error":"正在退回，等它完成再试"}"#, .rewind), lost = await said(502, "", .rewind)
        XCTAssertEqual(old, RoomSelection.tooOld)
        XCTAssertEqual(busy, "没有删除：正在退回，等它完成再试")
        XCTAssertEqual(lost, RoomSelection.unsureBack)
        XCTAssertFalse(lost.hasPrefix(RoomSelection.not))
        XCTAssertFalse(RoomSelection.unsure.hasPrefix(RoomSelection.not))
    }

    // by their numbers alone (user #4742)

    func testNumbersNeverLoadedCountAsHadByAll() throws {
        let r = try room()
        var s = chosen([1], in: r)
        XCTAssertEqual(s.ways(in: r), [.delete])
        XCTAssertNil(s.add([7, 8], most: 5000))
        XCTAssertEqual(s.seqs, [1, 7, 8])
        XCTAssertEqual(s.ways(in: r), [.delete, .tell, .rewind])
        XCTAssertTrue(s.says(.tell, in: r).hasSuffix("会发一句，让已收到的成员忽略它们。"))
        XCTAssertTrue(s.says(.rewind, in: r).contains("碰到过它们的成员都会退回。每个成员退到"))
        XCTAssertEqual(s.add(100...5100, most: 5000), 5004)
        XCTAssertEqual(s.count, 3, "nothing is changed when it would be too many")
        s.leave { $0 > 1 }
        XCTAssertEqual(s.ways(in: r), [.delete])
    }

    func testTheNumbersAsked() async throws {
        let t = StubTransport { _ in (200, #"{"seqs":[2,3],"total":9}"#) }
        let api = DaemonClient(port: 4711, transport: t)
        let got = try await api.messageNumbers(in: "r", from: "alpha", before: 9)
        XCTAssertEqual(got, RoomSeqs(seqs: [2, 3], total: 9))
        XCTAssertEqual(got?.isWhole, false)
        _ = try await api.messageNumbers(in: "r", from: nil, after: 1, before: 4)
        XCTAssertEqual(t.requests.map { $0.url?.query }, ["from=alpha&before=9", "main=1&after=1&before=4"])
        for body in ["404 Not Found", #"{"error":"not found"}"#] {
            let old = DaemonClient(port: 4711, transport: StubTransport { _ in (404, body) })
            let none = try await old.messageNumbers(in: "r", from: nil)
            XCTAssertNil(none)
        }
        let dissolved = DaemonClient(port: 4711, transport: StubTransport { _ in (404, #"{"error":"没有这个房间"}"#) })
        do { _ = try await dissolved.messageNumbers(in: "r", from: nil); XCTFail("the room is gone, the service is not old") } catch {}
    }

    func testAMembersPages() {
        func m(_ n: Int, deleted: Bool = false) -> RoomMessage { RoomMessage(seq: n, from: "alpha", text: "x", deleted: deleted) }
        var t = MemberTalk("alpha")
        t.take(newest: [m(9), m(8, deleted: true), m(7)], more: true, numbers: nil)
        XCTAssertEqual(t.messages.map(\.seq), [7, 9])
        XCTAssertFalse(t.take(older: [m(3)], before: 8, more: true), "not the page before what is here")
        XCTAssertTrue(t.take(older: [m(5), m(4)], before: 7, more: false))
        // Deleted since, the numbers say; the ones before those given say nothing.
        t.take(newest: [m(10), m(9), m(7)], more: true, numbers: RoomSeqs(seqs: [5, 7, 9, 10], total: 5))
        XCTAssertEqual(t.messages.map(\.seq), [4, 5, 7, 9, 10])
        t.take(newest: [m(10), m(9), m(7)], more: true, numbers: RoomSeqs(seqs: [5, 7, 9, 10], total: 4))
        XCTAssertEqual(t.messages.map(\.seq), [5, 7, 9, 10])
        XCTAssertFalse(t.more)
        // More than a page said since: what is between is not here, nor is what was before it.
        t.take(newest: [m(30), m(29)], more: true, numbers: nil)
        XCTAssertEqual(t.messages.map(\.seq), [29, 30])
        XCTAssertTrue(t.more)
        XCTAssertEqual(t.oldest, 29)
    }

    // lead #4925: new daemon (`member != nil`) honours `live=1` and omits deleted items; missing items in the covered
    // range are inferred deleted, while older daemon (`member == nil`) only removes explicit `deleted: true`.
    func testMemberTalkLiveInfersDeletionsInCoveredRangeAndNotOnOldDaemon() {
        func m(_ n: Int, deleted: Bool = false) -> RoomMessage { RoomMessage(seq: n, from: "alpha", text: "x", deleted: deleted) }
        var modern = MemberTalk("alpha", seat: RoomSeat(handle: "alpha", member: "m1"))
        modern.take(newest: [m(5), m(6), m(7), m(8)], more: true, numbers: nil)
        XCTAssertEqual(modern.messages.map(\.seq), [5, 6, 7, 8])
        // #7 deleted elsewhere; newest page covers [6, ∞) -> #7 inferred deleted, #5 (< 6) stays untouched.
        let gone = modern.take(newest: [m(6), m(8), m(9)], more: true, numbers: nil)
        XCTAssertEqual(gone, [7])
        XCTAssertEqual(modern.messages.map(\.seq), [5, 6, 8, 9])
        XCTAssertTrue(modern.gone.contains(7))

        // Old daemon (`member == nil`): does not infer by omission.
        var legacy = MemberTalk("alpha", seat: RoomSeat(handle: "alpha", member: nil))
        legacy.take(newest: [m(5), m(6), m(7), m(8)], more: true, numbers: nil)
        let legacyGone = legacy.take(newest: [m(6), m(8), m(9)], more: true, numbers: nil)
        XCTAssertTrue(legacyGone.isEmpty)
        XCTAssertEqual(legacy.messages.map(\.seq), [5, 6, 8, 9])
    }

    // review #4944 & #4978: when most messages are deleted elsewhere, refresh fills the page with earlier ones and
    // bumps generation so an in-flight older fetch is dropped.
    func testMemberTalkHeavyDeletionsPullEarlierMessagesAndDropStaleOlderPage() {
        func m(_ n: Int) -> RoomMessage { RoomMessage(seq: n, from: "alpha", text: "x") }
        var t = MemberTalk("alpha", seat: RoomSeat(handle: "alpha", member: "m1"))
        t.take(newest: (29...128).map(m), more: true, numbers: nil)
        let inFlightGen = t.generation
        XCTAssertEqual(t.oldest, 29)
        XCTAssertTrue(t.more)

        // 99 newer messages (#30..#128) deleted elsewhere; refresh returns the remaining 29 (#1..#29, !more).
        let gone = t.take(newest: (1...29).map(m), more: false, numbers: nil)
        XCTAssertEqual(gone, Set(30...128))
        XCTAssertEqual(t.messages.map(\.seq), Array(1...29))
        XCTAssertEqual(t.oldest, 1)
        XCTAssertFalse(t.more)
        XCTAssertGreaterThan(t.generation, inFlightGen)
        XCTAssertFalse(t.take(older: [m(20)], before: 29, more: true, generation: inFlightGen))
    }

    // lead #4940: 30 s `messages/numbers` check removes older deleted items within [from, asked] without touching
    // messages older than the 5000 cap or newer than `asked`.
    func testMemberTalkApplyNumbersRespectsAskedAndFiveThousandCap() {
        func m(_ n: Int) -> RoomMessage { RoomMessage(seq: n, from: "alpha", text: "x") }
        var t = MemberTalk("alpha", seat: RoomSeat(handle: "alpha", member: "m1"))
        t.take(newest: [m(500), m(600), m(700)], more: true, numbers: nil)
        XCTAssertTrue(t.take(older: [m(10), m(20)], before: 500, more: true))
        let asked = t.newest // 700
        // Suppose #800 arrives while `numbers` is in flight:
        t.take(newest: [m(500), m(600), m(700), m(800)], more: true, numbers: nil)
        // Truncated numbers (total 6000 > seqs.count, window starts at 500): #600 is deleted, #10/#20 are below window,
        // #800 is above `asked`.
        let went = t.apply(numbers: RoomSeqs(seqs: [500, 700], total: 6000), asked: asked)
        XCTAssertEqual(went, [600])
        XCTAssertEqual(t.messages.map(\.seq), [10, 20, 500, 700, 800])
        XCTAssertTrue(t.more)

        // Whole numbers saying only [500, 700, 800] remain: #10/#20 removed and `more` becomes false.
        let went2 = t.apply(numbers: RoomSeqs(seqs: [500, 700, 800], total: 3), asked: 800)
        XCTAssertEqual(went2, [10, 20])
        XCTAssertEqual(t.messages.map(\.seq), [500, 700, 800])
        XCTAssertFalse(t.more)
    }

    func testMessagesOfMemberSendsLiveParam() async throws {
        let transport = StubTransport { _ in (200, #"{"messages":[]}"#) }
        let client = DaemonClient(port: 4711, transport: transport)
        _ = try await client.messages(of: "alpha", member: "m1", before: 50, in: "r1")
        XCTAssertEqual(transport.requests.first?.url?.query, "from=alpha&limit=100&live=1&member=m1&before=50")
    }
}
