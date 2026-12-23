import Foundation
import XCTest
@testable import AgentSwitchKit

/// Batch 2 item 5 (batch2-item5.md; lead #2711, iPhone #2718): a room's page reads only what is new, now and then whole;
/// review #2754–#2777 as on Android.
final class RoomReadsTests: XCTestCase {
    private let t0 = ContinuousClock.now
    private let lan = APIEndpoint(host: "192.168.1.5", port: 4713, kind: .lan)

    private static func m(_ seq: Int, _ text: String = "", deleted: Bool = false) -> RoomMessage {
        RoomMessage(seq: seq, from: "ui", text: text.isEmpty ? "说 \(seq)" : text, deleted: deleted)
    }

    private static func room(_ seqs: some Sequence<Int>, name: String = "周末小组", last: Int? = nil) -> RoomDetail {
        let messages = seqs.map { m($0) }
        return RoomDetail(room: RoomInfo(id: "r1", name: name, lastSeq: last ?? messages.last?.seq ?? 0), seats: [], messages: messages)
    }

    private func at(_ seconds: Int) -> ContinuousClock.Instant { t0 + .seconds(seconds) }

    /// The page's room after a take, as RoomPageModel puts it.
    private func shown(_ take: RoomReads.Take, before: RoomDetail?) -> RoomDetail? {
        if case .room(let detail, _, _) = take { return detail }
        return before
    }

    // MARK: - after

    func testWithMessagesItAsksForThoseAfterAndAddsThemInOrderOnce() {
        var reads = RoomReads()
        let first = reads.next(now: at(0))
        XCTAssertNil(first.after, "the first read is whole")
        let page = shown(reads.took(first, (Self.room(1...5), "\"w1\""), before: nil, now: at(0)), before: nil)
        let ask = reads.next(now: at(2))
        XCTAssertEqual(ask.after, 5)
        XCTAssertNil(ask.etag, "an after's version is not a whole one's")
        let take = reads.took(ask, (Self.room(6...7, name: "改了名"), "\"a1\""), before: page, now: at(2))
        guard case .room(let detail, let came, let startOver) = take else { return XCTFail("\(take)") }
        XCTAssertEqual(detail.messages.map(\.seq), Array(1...7))
        XCTAssertEqual(came.map(\.seq), [6, 7])
        XCTAssertFalse(startOver)
        XCTAssertEqual(detail.room.name, "改了名", "the rest stands in place of what was")
        let more = reads.next(now: at(4))
        XCTAssertEqual(more.after, 7)
        XCTAssertNil(more.etag, "another after: the version of the one before is not its")
    }

    /// Review #4895: "unchanged" to one asked without a version says nothing of the room; to one with, that it is as it was.
    func testUnchangedCountsOnlyAgainstAVersion() {
        var reads = RoomReads()
        let page = shown(reads.took(reads.next(now: at(0)), (Self.room(1...5), "\"w1\""), before: nil, now: at(0)), before: nil)
        reads.again()
        let versioned = reads.next(now: at(1))
        XCTAssertEqual(versioned.etag, "\"w1\"")
        guard case .same = reads.took(versioned, nil, before: page, now: at(1)) else { return XCTFail("as it was") }
        reads.again()
        reads.forget()
        let whole = reads.next(now: at(2))
        XCTAssertNil(whole.etag)
        guard case .late = reads.took(whole, nil, before: page, now: at(2)) else { return XCTFail("nothing was said") }
        XCTAssertNil(reads.next(now: at(3)).after, "still to be read whole")
    }

    /// Review #2754: the room keeps its last 200; every one that came goes to the page, and what falls off the top
    /// stays in the timeline.
    func testEveryOneThatCameIsThePagesThoughTheRoomKeepsItsLast() {
        var reads = RoomReads()
        let page = shown(reads.took(reads.next(now: at(0)), (Self.room(1...200), nil), before: nil, now: at(0)), before: nil)
        let ask = reads.next(now: at(2))
        let take = reads.took(ask, (Self.room(201...500), nil), before: page, now: at(2))
        guard case .room(let detail, let came, _) = take else { return XCTFail("\(take)") }
        XCTAssertEqual(detail.messages.map(\.seq), Array(301...500))
        XCTAssertEqual(came.count, 300)
        var timeline = RoomTimeline(detail: page)
        timeline.putAbove([Self.m(-1)])
        timeline.show(detail, came: came)
        XCTAssertEqual(timeline.older.map(\.seq), [-1] + Array(1...300), "the timeline loses none of them")
        XCTAssertEqual(timeline.shown.map(\.seq), [-1] + Array(1...500))
    }

    // MARK: - whole

    func testWholeFirstAfterAFailureAfterAgainAndEveryThirtySeconds() {
        var reads = RoomReads()
        var page: RoomDetail?
        func read(_ s: Int, _ seqs: ClosedRange<Int>) -> Int? {
            let ask = reads.next(now: at(s))
            page = shown(reads.took(ask, (Self.room(seqs), nil), before: page, now: at(s)), before: page)
            return ask.after
        }
        XCTAssertNil(read(0, 1...3))
        XCTAssertEqual(read(2, 4...4), 3)
        let lost = reads.next(now: at(4))
        XCTAssertEqual(lost.after, 4)
        XCTAssertTrue(reads.failed(lost))
        XCTAssertNil(read(6, 1...5), "the connection back: whole")
        XCTAssertEqual(read(8, 6...6), 5)
        reads.again()
        XCTAssertNil(read(10, 1...6), "on screen again: whole")
        XCTAssertEqual(read(39, 7...7), 6)
        XCTAssertNil(reads.next(now: at(40)).after, "30 s since the last whole read")
    }

    /// What an after cannot see (deleted, taken back) is seen by the whole read: its messages stand in place of the
    /// page's, number by number.
    func testAWholeReadPutsTheRoomsLastInPlaceOfWhatThePageHad() {
        var reads = RoomReads()
        let page = shown(reads.took(reads.next(now: at(0)), (Self.room(1...5), nil), before: nil, now: at(0)), before: nil)
        reads.again()
        let ask = reads.next(now: at(2))
        var now = Self.room(1...5)
        now = now.with(messages: now.messages.map { $0.seq == 3 ? Self.m(3, "这条消息已删除", deleted: true) : $0 })
        guard case .room(let detail, _, let startOver) = reads.took(ask, (now, nil), before: page, now: at(2)) else { return XCTFail() }
        XCTAssertFalse(startOver)
        XCTAssertEqual(detail.message(3)?.deleted, true)
    }

    /// Review #2777: exactly as many as an after brings at most — there may be more: they are said to the outbox, the
    /// page lets go of what it has and reads whole at once, with nothing between.
    func testExactlyTheMostAnAfterBringsIsReadWholeAtOnce() {
        var reads = RoomReads()
        let page = shown(reads.took(reads.next(now: at(0)), (Self.room(1...3), nil), before: nil, now: at(0)), before: nil)
        let ask = reads.next(now: at(2))
        XCTAssertEqual(ask.after, 3)
        guard case .again(let came) = reads.took(ask, (Self.room(4...1003), nil), before: page, now: at(2)) else { return XCTFail() }
        XCTAssertEqual(came.count, 1000)
        let whole = reads.next(now: at(2))
        XCTAssertNil(whole.after)
        // The page has let go: the whole read starts it again, not over again.
        guard case .room(let detail, _, let startOver) = reads.took(whole, (Self.room(1004...1203), nil), before: nil, now: at(2)) else { return XCTFail() }
        XCTAssertFalse(startOver)
        XCTAssertEqual(detail.messages.count, 200)
        XCTAssertEqual(reads.next(now: at(4)).after, 1203)

        var fewer = RoomReads()
        let had = shown(fewer.took(fewer.next(now: at(0)), (Self.room(1...3), nil), before: nil, now: at(0)), before: nil)
        guard case .room = fewer.took(fewer.next(now: at(2)), (Self.room(4...1002), nil), before: had, now: at(2)) else { return XCTFail("999: all there is") }
    }

    /// Review #2759: a whole read of a full page all after what the page has (an answer's, or the copy kept from
    /// before) may not reach it: the page starts over from it. One that reaches it, or is not full, does not.
    /// Review #4777 ①, lead #4778: #150, read above, is `web`'s; it leaves and another takes the name — the service has
    /// what the first said under its new name, but no read of the last 200 reaches #150.
    func testANameAnothersSinceLetsGoOfAllThatWasRead() throws {
        func room(_ seqs: ClosedRange<Int>, _ seats: String, by: String) throws -> RoomDetail {
            let said = seqs.map { #"{"seq":\#($0),"from":"\#($0 > 500 ? "web" : by)","text":"x"}"# }.joined(separator: ",")
            return try JSONDecoder().decode(RoomDetail.self, from: Data(#"{"room":{"id":"r"},"seats":[{"handle":"you","kind":"user","member":"y"},\#(seats)],"messages":[\#(said)]}"#.utf8))
        }
        let old = #"{"handle":"web","kind":"session","member":"a","joinedAt":7}"#
        let new = #"{"handle":"web-2","kind":"session","member":"a","joinedAt":7},{"handle":"web","kind":"session","member":"b","joinedAt":7}"#
        for whole in [false, true] {
            var reads = RoomReads(), timeline = RoomTimeline()
            func read(_ s: Int, _ detail: RoomDetail) -> RoomReads.Take {
                let ask = reads.next(now: at(s)), take = reads.took(ask, (detail, nil), before: timeline.detail, now: at(s))
                XCTAssertEqual(ask.after == nil, s == 0 || s >= 30 || s == 3)
                switch take {
                case .room(let room, let came, let startOver): timeline.show(room, came: came, startOver: startOver)
                case .again: timeline.startOver()
                default: XCTFail("\(take)")
                }
                return take
            }
            _ = read(0, try room(301...500, old, by: "web"))
            timeline.putAbove(try room(101...300, old, by: "web").messages)
            // One new to the room, one that left, another terminal: nothing is let go.
            _ = read(1, try room(501...501, #"{"handle":"web","kind":"session","member":"a","terminal":"t9","left":9},{"handle":"api","kind":"session","member":"c"}"#, by: "web"))
            XCTAssertEqual(reads.moves, 0)
            let row = RoomMember(try XCTUnwrap(timeline.message(150)).from, in: timeline.detail)
            // Only the name changed, nothing was said: an `after`'s answer with no message in it says so too.
            let early = reads.next(now: at(whole ? 31 : 2)), found = reads.next(now: at(whole ? 31 : 2))
            let news = try whole ? room(302...501, new, by: "web-2") : room(502...502, new, by: "web-2").with(messages: [])
            guard case .again = reads.took(early, (news, "v2"), before: timeline.detail, now: at(whole ? 31 : 2)) else { return XCTFail("read whole at once") }
            timeline.startOver()
            XCTAssertTrue(timeline.shown.isEmpty)
            // Asked before that was known: late, whatever it brings.
            XCTAssertEqual(reads.took(found, (try room(302...501, old, by: "web"), "v1"), before: timeline.detail, now: at(whole ? 31 : 2)), .late)
            let anew = reads.next(now: at(whole ? 32 : 3))
            XCTAssertTrue(anew.after == nil && anew.etag == nil)
            guard case .room(let room1, let came, _) = reads.took(anew, (try room(302...501, new, by: "web-2"), "v3"), before: timeline.detail, now: at(whole ? 32 : 3)) else { return XCTFail("the room") }
            timeline.show(room1, came: came)
            XCTAssertEqual(reads.moves, 1)
            XCTAssertNil(timeline.message(150), "read again above, not kept")
            XCTAssertEqual(timeline.message(400)?.from, "web-2")
            // The menu still up from the old row is of the one before.
            XCTAssertFalse(row.isStill(in: try XCTUnwrap(timeline.detail)))
            XCTAssertEqual(row.query.map(\.value), ["web", "a"])
            timeline.putAbove(try room(101...300, new, by: "web-2").messages)
            XCTAssertEqual(timeline.message(150)?.from, "web-2")
        }
    }

    /// Review #4808 ②: as many new as come at once, and with them another of the name.
    func testANameAnothersIsSeenHoweverMuchCame() throws {
        func room(_ seqs: ClosedRange<Int>, _ member: String) throws -> RoomDetail {
            let said = seqs.map { #"{"seq":\#($0),"from":"web","text":"x"}"# }.joined(separator: ",")
            return try JSONDecoder().decode(RoomDetail.self, from: Data(#"{"room":{"id":"r"},"seats":[{"handle":"web","kind":"session","member":"\#(member)"}],"messages":[\#(said)]}"#.utf8))
        }
        var reads = RoomReads()
        let first = try room(1...101, "a")
        _ = reads.took(reads.next(now: at(0)), (first, nil), before: nil, now: at(0))
        let ask = reads.next(now: at(1)), beside = reads.next(now: at(1))
        XCTAssertEqual(ask.after, 101)
        guard case .again = reads.took(ask, (try room(102...1101, "b"), nil), before: first, now: at(1)) else { return XCTFail("read whole") }
        XCTAssertEqual(reads.moves, 1)
        XCTAssertEqual(reads.took(beside, (first, nil), before: first, now: at(1)), .late)
        XCTAssertNil(reads.next(now: at(2)).after)
    }

    func testAWholeReadThatDoesNotReachWhatThePageHasStartsItOver() {
        var reads = RoomReads()
        reads.known(Self.room(1...10).messages)
        let ask = reads.next(now: at(0))
        XCTAssertNil(ask.after, "a copy kept from before is no whole read")
        guard case .room(_, _, let startOver) = reads.took(ask, (Self.room(500...699), nil), before: Self.room(1...10), now: at(0)) else { return XCTFail() }
        XCTAssertTrue(startOver)
        XCTAssertEqual(reads.next(now: at(2)).after, 699)

        var reaching = RoomReads()
        reaching.known(Self.room(1...10).messages)
        guard case .room(_, _, let overlaps) = reaching.took(reaching.next(now: at(0)), (Self.room(10...209), nil), before: nil, now: at(0)) else { return XCTFail() }
        XCTAssertFalse(overlaps)

        var short = RoomReads()
        short.known(Self.room(1...10).messages)
        guard case .room(_, _, let few) = short.took(short.next(now: at(0)), (Self.room(500...699).with(messages: Array(Self.room(500...698).messages)), nil), before: nil, now: at(0)) else { return XCTFail() }
        XCTAssertFalse(few, "fewer than a page: the room has no more")
        var timeline = RoomTimeline(detail: Self.room(2...3))
        timeline.putAbove([Self.m(1)])
        timeline.show(Self.room(500...699), came: Self.room(500...699).messages, startOver: true)
        XCTAssertEqual(timeline.shown.map(\.seq), Array(500...699), "nothing of before")
    }

    /// One deleted or taken back above the room's last messages, which no read reaches: as a read would have it now.
    func testADeletedCopyHasNoWordsNorFilesAndKeepsItsPlace() {
        let one = RoomMessage(seq: 7, from: "ui", replyTo: 3, text: "看 a.png", at: 9, files: ["a.png"], topic: 2, alsoRoom: true, cid: "c7")
        let gone = one.asDeleted()
        XCTAssertTrue(gone.deleted)
        XCTAssertEqual(gone.text, "")
        XCTAssertEqual(gone.files, [])
        XCTAssertEqual([gone.seq, gone.replyTo, gone.topic], [7, 3, 2])
        XCTAssertEqual(gone.at, 9)
        XCTAssertTrue(gone.alsoRoom)
        XCTAssertEqual(gone.cid, "c7")
    }

    /// Review #3055: deleted here while the room's last had it — the next whole read leaves it above, and a read asked
    /// before the deletion brings its words back: shown deleted all the same. A page read above later too.
    func testDeletedHereStaysDeletedWhateverComes() {
        var timeline = RoomTimeline()
        timeline.show(Self.room(1...200))
        timeline.deleted([1])
        XCTAssertEqual(timeline.message(1)?.deleted, true, "at once")
        // A read asked before the deletion: #1 with its words.
        timeline.show(Self.room(1...200), came: Self.room(1...200).messages)
        XCTAssertEqual(timeline.message(1)?.deleted, true, "a read from before brings no words back")
        timeline.show(Self.room(2...201), came: Self.room(2...201).messages)
        XCTAssertEqual(timeline.older.map(\.seq), [1])
        XCTAssertEqual(timeline.message(1)?.deleted, true, "fallen off the top, still deleted")
        XCTAssertEqual(timeline.message(1)?.text, "")
        timeline.deleted([150])
        timeline.startOver()
        timeline.show(Self.room(100...299))
        timeline.putAbove(Self.room(1...99).messages + [Self.m(150)])
        XCTAssertEqual(timeline.message(1)?.deleted, true, "a page above read after")
        XCTAssertEqual(timeline.message(150)?.deleted, true)
        XCTAssertEqual(timeline.message(2)?.deleted, false, "only those deleted here")

        // The user's own, said back and deleted before a read had it; an after asked before brings it with many more.
        var own = RoomTimeline()
        own.show(Self.room(1...200))
        own.deleted([201])
        own.show(Self.room(251...450), came: Self.room(201...450).messages)
        XCTAssertEqual(own.message(201)?.deleted, true, "come with an after and fallen above at once")
        XCTAssertEqual(own.message(202)?.deleted, false)
    }

    /// Review #3534: the page above read twice (by a read above and by a jump's, both above the same first) is put once:
    /// each message once, so no row and no jump's target twice; one here stays as it is, not the later read's copy.
    func testAPageAboveReadTwiceIsPutOnce() {
        var timeline = RoomTimeline()
        timeline.show(Self.room(301...500))
        let first = timeline.putAbove(Self.room(101...300).messages)
        let again = timeline.putAbove(Self.room(101...300).messages)
        XCTAssertEqual(timeline.shown.map(\.seq), Array(101...500), "each once, in order")
        XCTAssertEqual([first, again], [200, 0], "the same page again adds none")
        // Overlapping what is here: only those not here.
        let more = timeline.putAbove(Self.room(1...150).messages)
        XCTAssertEqual(more, 100)
        XCTAssertEqual(timeline.shown.map(\.seq), Array(1...500))

        var kept = RoomTimeline()
        kept.show(Self.room(301...500))
        kept.putAbove([Self.m(250, "先到的")])
        kept.putAbove([Self.m(250, "后到的"), Self.m(249)])
        XCTAssertEqual(kept.message(250)?.text, "先到的", "the one here kept")
        XCTAssertEqual(kept.shown.map(\.seq), [249, 250] + Array(301...500))
    }

    /// Review #3080: the user's own, said back to the outbox and no read has it yet, deleted here: shown deleted though
    /// the next read fails; and one taken back that the page let go of (exactly the most an after brings), the whole
    /// read after failing, the same.
    func testWhatTheMacSaidBackIsShownDeletedToo() {
        let own = RoomMessage(seq: 201, from: "you", text: "line 201", files: ["demo.png"], cid: "c201")
        var timeline = RoomTimeline()
        timeline.show(Self.room(1...200))
        XCTAssertEqual(timeline.notYetRead([own]).map(\.text), ["line 201"])
        timeline.deleted([201])
        let shown = timeline.notYetRead([own])
        XCTAssertEqual(shown.map(\.seq), [201])
        XCTAssertEqual(shown.first?.deleted, true)
        XCTAssertEqual(shown.first?.text, "")
        XCTAssertEqual(shown.first?.files, [])

        let first = RoomMessage(seq: 1, from: "you", text: "line 1", cid: "c1")
        var over = RoomTimeline()
        over.show(Self.room(1...3))
        over.deleted([1])
        over.startOver()
        XCTAssertEqual(over.notYetRead([first]).first?.deleted, true, "the page let go: no last, and still deleted")
        XCTAssertEqual(over.notYetRead([RoomMessage(seq: 2, from: "you", text: "line 2")]).first?.deleted, false)
        XCTAssertEqual(over.notYetRead([RoomMessage(seq: 5, from: "you", text: "in a topic", topic: 4)]), [], "a topic's own")
    }

    // MARK: - versions

    /// Review #2756: each kind's version is its own, an after's only for the same after; a 304 brings back the room as
    /// that kind's last answer had it, when the other kind's came since.
    func testTheVersionsAreKeptApartAndA304BringsBackItsOwnRoom() {
        var reads = RoomReads()
        var page: RoomDetail? = nil
        let whole = reads.next(now: at(0))
        page = shown(reads.took(whole, (Self.room(1...3, name: "A"), "\"w1\""), before: page, now: at(0)), before: page)
        let after = reads.next(now: at(2))
        XCTAssertEqual(after.after, 3)
        XCTAssertNil(after.etag)
        page = shown(reads.took(after, (Self.room([], name: "B", last: 3), "\"a1\""), before: page, now: at(2)), before: page)
        XCTAssertEqual(page?.room.name, "B")
        XCTAssertEqual(page?.messages.map(\.seq), [1, 2, 3])
        let again = reads.next(now: at(4))
        XCTAssertEqual(again.after, 3)
        XCTAssertEqual(again.etag, "\"a1\"", "the same after: its own version")
        XCTAssertEqual(reads.took(again, nil, before: page, now: at(4)), .same)
        reads.again()
        let back = reads.next(now: at(6))
        XCTAssertNil(back.after)
        XCTAssertEqual(back.etag, "\"w1\"", "a whole read is asked with a whole one's version")
        let take = reads.took(back, nil, before: page, now: at(6))
        guard case .room(let restored, _, false) = take else { return XCTFail("\(take)") }
        XCTAssertEqual(restored.room.name, "A", "the room as the whole read had it")
        XCTAssertEqual(reads.took(reads.next(now: at(8)), nil, before: restored, now: at(8)), .room(Self.room([1, 2, 3], name: "B", last: 3), messages: [], startOver: false))
    }

    /// The page put in something no answer had (the user's own, said back): the next answer is no 304, and its after is
    /// still the last read.
    func testForgottenTheNextAnswerIsWhole() {
        var reads = RoomReads()
        let page = shown(reads.took(reads.next(now: at(0)), (Self.room(1...3), "\"w1\""), before: nil, now: at(0)), before: nil)
        _ = reads.took(reads.next(now: at(2)), (Self.room([], last: 3), "\"a1\""), before: page, now: at(2))
        reads.forget()
        let ask = reads.next(now: at(4))
        XCTAssertEqual(ask.after, 3)
        XCTAssertNil(ask.etag)
        reads.again()
        XCTAssertNil(reads.next(now: at(6)).etag)
    }

    // MARK: - order

    /// Review #2755, #2760: answers and failures in the order asked, whole or after: a late one leaves the page as it
    /// is — no room, no error, no whole read asked for.
    func testLateAnswersAndFailuresAreLetGo() {
        var reads = RoomReads()
        let page = shown(reads.took(reads.next(now: at(0)), (Self.room(1...3), nil), before: nil, now: at(0)), before: nil)
        let old = reads.next(now: at(2))
        reads.again()
        let new = reads.next(now: at(2))
        XCTAssertEqual(old.after, 3)
        XCTAssertNil(new.after)
        _ = reads.took(new, (Self.room(1...5), nil), before: page, now: at(2))
        XCTAssertEqual(reads.took(old, (Self.room([4]), nil), before: page, now: at(3)), .late)
        XCTAssertFalse(reads.failed(old))
        XCTAssertEqual(reads.next(now: at(4)).after, 5, "a late failure asks for no whole read")

        let first = reads.next(now: at(6))
        let second = reads.next(now: at(6))
        XCTAssertTrue(reads.failed(second))
        XCTAssertEqual(reads.took(first, (Self.room([6]), nil), before: page, now: at(7)), .late, "a later failure was taken")
    }

    // MARK: - the Mac

    /// `after` goes in the query; every read of the room is its own (review #2776); an after's answer is not kept for the
    /// next start, a whole one's is.
    func testTheReadAsksAfterGoesAloneAndIsNotKept() async throws {
        let transport = FakeTransport { req, _ in
            try await Task.sleep(for: .milliseconds(100))
            let after = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "after" }
            let messages = after == nil ? #"[{"seq":1,"from":"ui","text":"一"}]"# : #"[{"seq":2,"from":"ui","text":"二"}]"#
            let body = #"{"room":{"id":"r1","name":"周末小组","lastSeq":2,"readSeq":0},"seats":[],"messages":"# + messages + "}"
            return (Data(body.utf8), httpResponse(req.url))
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        var built = AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: transport, token: "t")
        built.coalescer = ReadCoalescer()
        built.cache = ResponseCache(folder: folder)
        let api = built
        async let a = api.room("r1", etag: nil)
        async let b = api.room("r1", etag: nil)
        _ = try await (a, b)
        XCTAssertEqual(transport.requests.count, 2, "not shared with the same read on its way")
        XCTAssertEqual(api.cached(["rooms", "r1"], as: RoomDetail.self)?.value.messages.map(\.seq), [1])
        let got = try await api.room("r1", etag: nil, after: 1)
        XCTAssertEqual(got?.room.messages.map(\.seq), [2])
        let query = URLComponents(url: try XCTUnwrap(transport.requests.last?.url), resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(query.first { $0.name == "after" }?.value, "1")
        XCTAssertEqual(query.first { $0.name == "main" }?.value, "1")
        XCTAssertEqual(api.cached(["rooms", "r1"], as: RoomDetail.self)?.value.messages.map(\.seq), [1], "the next start shows the whole read")
        XCTAssertFalse(ResponseCache.keeps(["rooms", "r1"], query: [URLQueryItem(name: "main", value: "1"), URLQueryItem(name: "after", value: "1")]))
    }
}
