import XCTest
@testable import AgentSwitchMacCore

/// Main chat timeline loading earlier pages before the latest 200 messages (user #4904 #3, #4907).
final class RoomMainHistoryTests: XCTestCase {
    private func msg(_ seq: Int, text: String = "x", topic: Int? = nil, alsoRoom: Bool = false, deleted: Bool = false) -> RoomMessage {
        RoomMessage(seq: seq, from: "alpha", text: text, deleted: deleted, topic: topic, alsoRoom: alsoRoom)
    }

    private func makeRoom(id: String = "r1", seqs: [Int], clearedSeq: Int? = nil) -> Room {
        let cleared = clearedSeq.map { #","cleared":{"at":1,"seq":\#($0)}"# } ?? ""
        let last = seqs.last ?? 0
        let json = #"{"room":{"id":"\#(id)","name":"dev","topic":"","paused":false,"lastSeq":\#(last),"readSeq":\#(last)\#(cleared)},"seats":[{"handle":"alpha","member":"m1","kind":"session","terminal":"t1","joinedAt":1,"addedBy":"you","canAdd":false,"byAgent":false,"muted":false,"state":"idle"}],"messages":[]}"#
        let base = try! JSONDecoder().decode(Room.self, from: Data(json.utf8))
        return base.with(messages: seqs.map { msg($0) })
    }

    func testInitialRoomUnder200IsAtStartAndFull200CanLoadMore() {
        var h = RoomMainHistory()
        let short = makeRoom(seqs: Array(1...50))
        _ = h.merge(fresh: short, previous: nil)
        XCTAssertTrue(h.atStart)
        XCTAssertFalse(h.canLoadMore(in: short))

        var h2 = RoomMainHistory()
        let full = makeRoom(seqs: Array(101...300))
        _ = h2.merge(fresh: full, previous: nil)
        XCTAssertFalse(h2.atStart)
        XCTAssertTrue(h2.canLoadMore(in: full))

        // Full 200 starting at seq 1: already at start.
        var h3 = RoomMainHistory()
        let fromOne = makeRoom(seqs: Array(1...200))
        _ = h3.merge(fresh: fromOne, previous: nil)
        XCTAssertTrue(h3.atStart)
        XCTAssertFalse(h3.canLoadMore(in: fromOne))

        // Full 200 right after cleared boundary: already at start.
        var h4 = RoomMainHistory()
        let afterClear = makeRoom(seqs: Array(51...250), clearedSeq: 50)
        _ = h4.merge(fresh: afterClear, previous: nil)
        XCTAssertTrue(h4.atStart)
        XCTAssertFalse(h4.canLoadMore(in: afterClear))
    }

    func testPrependOlderPagesAndStopAtBeginningOrShortPage() {
        var h = RoomMainHistory()
        var room = makeRoom(seqs: Array(201...400))
        room = h.merge(fresh: room, previous: nil)
        XCTAssertTrue(h.canLoadMore(in: room))

        let g1 = h.generation
        let page1 = (101...200).map { msg($0) }
        room = h.prepend(page1, before: 201, limit: 100, currentRoom: room, clearedSeq: nil, generation: g1)!
        XCTAssertEqual(room.messages.count, 300)
        XCTAssertEqual(room.messages.first?.seq, 101)
        XCTAssertEqual(room.messages.last?.seq, 400)
        XCTAssertTrue(h.canLoadMore(in: room))

        // Wrong `before` cursor is ignored.
        XCTAssertNil(h.prepend([msg(50)], before: 201, limit: 100, currentRoom: room, clearedSeq: nil, generation: g1))

        // Second page reaches seq 1 (or short page): stops cleanly.
        let page2 = (1...50).map { msg($0) }
        room = h.prepend(page2, before: 101, limit: 100, currentRoom: room, clearedSeq: nil, generation: g1)!
        XCTAssertEqual(room.messages.count, 350)
        XCTAssertEqual(room.messages.first?.seq, 1)
        XCTAssertTrue(h.atStart)
        XCTAssertFalse(h.canLoadMore(in: room))
    }

    func testPollMergeCarriesSlidMessagesWithoutGapAndResetsOnUnbridgedGap() {
        var h = RoomMainHistory()
        var room = makeRoom(seqs: Array(201...400))
        room = h.merge(fresh: room, previous: nil)
        room = h.prepend((101...200).map { msg($0) }, before: 201, limit: 100, currentRoom: room, clearedSeq: nil, generation: h.generation)!
        XCTAssertEqual(room.messages.first?.seq, 101)

        // 5 new messages arrive: fresh snapshot slides to 206...405. Messages 201...205 must be carried over with no gap.
        let fresh = makeRoom(seqs: Array(206...405))
        room = h.merge(fresh: fresh, previous: room)
        XCTAssertEqual(room.messages.count, 305)
        XCTAssertEqual(room.messages.map(\.seq), Array(101...405))

        // Unbridged jump (>200 new messages in one poll: 700...899 has no overlap with 101...405): resets cleanly.
        let jumped = makeRoom(seqs: Array(700...899))
        let genBefore = h.generation
        room = h.merge(fresh: jumped, previous: room)
        XCTAssertEqual(room.messages.map(\.seq), Array(700...899))
        XCTAssertGreaterThan(h.generation, genBefore)
        XCTAssertFalse(h.loadedOlder)
        XCTAssertTrue(h.canLoadMore(in: room))
    }

    func testStaleOlderFetchDroppedAfterClearAndMarkDeletedUpdatesOlder() {
        var h = RoomMainHistory()
        var room = makeRoom(seqs: Array(201...400))
        room = h.merge(fresh: room, previous: nil)
        let staleGen = h.generation
        room = h.prepend((101...200).map { msg($0) }, before: 201, limit: 100, currentRoom: room, clearedSeq: nil, generation: staleGen)!

        // Mark an older message (#150) deleted.
        let updated = h.markDeleted([150], in: room)
        XCTAssertNotNil(updated)
        XCTAssertTrue(updated?.messages.first { $0.seq == 150 }?.deleted == true)
        room = updated!

        // Room cleared up to #250: older messages dropped and generation bumped.
        h.cleared(upTo: 250)
        XCTAssertGreaterThan(h.generation, staleGen)
        XCTAssertNil(h.prepend([msg(90)], before: 101, limit: 100, currentRoom: room, clearedSeq: 250, generation: staleGen))
    }

    func testMainMessagesRouteUsesMainBeforeAndLimit() async throws {
        let transport = StubTransport { _ in (200, #"{"messages":[{"seq":10,"from":"alpha","to":[],"text":"hi","at":1}]}"#) }
        let client = DaemonClient(port: 4711, transport: transport)
        let got = try await client.mainMessages(before: 201, limit: 100, in: "r1")
        XCTAssertEqual(got.map(\.seq), [10])
        XCTAssertEqual(transport.requests.first?.url?.query, "main=1&before=201&limit=100")
    }
}
