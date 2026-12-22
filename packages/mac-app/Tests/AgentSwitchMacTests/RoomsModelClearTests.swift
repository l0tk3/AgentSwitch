import XCTest
@testable import AgentSwitchMac
@testable import AgentSwitchMacCore

/// A made-up service: answers by method and path; a path held answers when it is let go. All else: 503.
private actor Service: HTTPTransport {
    private(set) var asked: [String] = []
    private(set) var clearBodies: [Data] = []
    private var answers: [String: (Int, String)] = [:]
    private var held: Set<String> = []
    private var waiting: [String: [CheckedContinuation<Void, Never>]] = [:]

    func answer(_ what: String, _ body: String) { answers[what] = (200, body) }
    func answer(_ what: String, _ status: Int, _ body: String) { answers[what] = (status, body) }
    func hold(_ what: String) { held.insert(what) }
    func letGo(_ what: String) { held.remove(what); for w in waiting.removeValue(forKey: what) ?? [] { w.resume() } }
    func isWaiting(_ what: String) -> Bool { !(waiting[what] ?? []).isEmpty }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let what = "\(request.httpMethod ?? "GET") \(request.url!.path)"
        asked.append(what)
        if what.hasSuffix("/clear") { clearBodies.append(request.httpBody ?? Data()) }
        // As it was when it was asked: held, it is the late answer.
        let (status, body) = answers[what] ?? (503, "{}")
        if held.contains(what) { await withCheckedContinuation { waiting[what, default: []].append($0) } }
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

/// The rooms page's own model when its messages are cleared, deleted or recalled, and answers come late (review #4597,
/// #4599; lead #4590, #4614).
@MainActor
final class RoomsModelClearTests: XCTestCase {
    private static let clear = "POST /rooms/r/clear", delete = "POST /rooms/r/messages/delete", say = "POST /rooms/r/messages"
    private static let done = #"{"ok":true,"cleared":{"at":2,"seq":2}}"#
    private static let list = #"{"rooms":[{"id":"r","name":"room","cleared":{"at":2,"seq":2}}]}"#

    private func detail(cleared: Bool = false) -> String {
        let said = cleared ? "" : #"{"seq":1,"from":"you","to":[],"text":"old","at":1},{"seq":2,"from":"alpha","to":["you"],"text":"old too","at":1}"#
        return #"{"room":{"id":"r","name":"room","topic":"","paused":false,"lastSeq":2,"readSeq":2\#(cleared ? #","cleared":{"at":2,"seq":2}"# : "")},"messages":[\#(said)],"seats":[{"handle":"alpha","kind":"session","terminal":"t","joinedAt":1,"addedBy":"you","canAdd":false,"byAgent":false,"muted":false,"state":"idle"}],"reads":{"1":["alpha"]}}"#
    }

    /// The room open, #1 being answered in the words "draft". Pinned: nothing is written to this Mac's settings.
    private func model(_ service: Service) throws -> RoomsModel {
        let m = RoomsModel()
        m.demo = true
        m.pinned = "r"
        m.show(demo: [], room: try JSONDecoder().decode(Room.self, from: Data(detail().utf8)))
        m.client = { DaemonClient(port: 4711, transport: service) }
        m.replyTo = 1
        m.draft = "draft"
        m.demo = false
        return m
    }

    private func until(_ what: String, _ met: () async -> Bool) async throws {
        for _ in 0..<300 { if await met() { return }; try await Task.sleep(for: .milliseconds(10)) }
        XCTFail("never: \(what)")
    }
    private func settle() async throws { try await Task.sleep(for: .milliseconds(100)) }

    // ① asked on one node, answered on another

    func testAClearingAskedOnTheNodeLeftIsNotSent() async throws {
        let a = Service(), b = Service()
        for service in [a, b] { await service.answer(Self.clear, Self.done) }
        let m = try model(a)
        m.askClear(m.room!.room)
        let asked = try XCTUnwrap(m.clearing)
        m.reset()
        XCTAssertNil(m.clearing)
        m.nodeId = "B"
        m.client = { DaemonClient(port: 4712, transport: b) }
        m.clearMessages(asked)
        // Come back to the first: that is another stay on it.
        m.reset()
        m.nodeId = nil
        m.clearMessages(asked)
        try await settle()
        let sent = await a.asked + b.asked
        XCTAssertFalse(sent.contains(Self.clear), "\(sent)")
    }

    func testMessagesChosenElsewhereOrOthersByNowAreNotDeleted() async throws {
        let a = Service(), b = Service()
        for service in [a, b] { await service.answer(Self.delete, #"{"ok":true}"#) }
        let m = try model(a), said = m.room!.messages
        m.select(said[0])
        m.askDeleteSelected(.delete)
        let first = try XCTUnwrap(m.deletingSelected)
        m.select(said[1])
        XCTAssertNil(m.deletingSelected, "the question goes with what it was asked of")
        m.deleteSelected(first)
        XCTAssertEqual(m.selection?.seqs, [1, 2])
        m.askDeleteSelected(.delete)
        let both = try XCTUnwrap(m.deletingSelected)
        m.askDelete(said[0])
        let one = try XCTUnwrap(m.deletingMessage)
        m.reset()
        XCTAssertNil(m.deletingMessage)
        m.nodeId = "B"
        m.client = { DaemonClient(port: 4712, transport: b) }
        m.selected = "r"
        m.deleteSelected(both)
        m.delete(one, tell: false)
        m.recall(one)
        try await settle()
        let sent = await a.asked + b.asked
        XCTAssertFalse(sent.contains { $0 == Self.delete || $0.hasPrefix("DELETE") }, "\(sent)")
    }

    // ② told of by the clearing's own answer, or by the list alone

    func testAClearingEmptiesThePageThoughNothingElseIsAnswered() async throws {
        let service = Service()
        await service.answer(Self.clear, Self.done)
        let m = try model(service)
        m.askClear(m.room!.room)
        m.clearMessages(try XCTUnwrap(m.clearing))
        try await until("emptied") { m.rows.isEmpty }
        XCTAssertNil(m.replyTo)
        XCTAssertEqual(m.draft, "draft")
        XCTAssertEqual(m.room?.room.clearedSeq, 2)
    }

    func testAClearingTheListAloneTellsOf() async throws {
        let service = Service()
        await service.answer("GET /rooms", Self.list)
        let m = try model(service)
        m.select(m.room!.messages[0])
        m.askDeleteSelected(.delete)
        await m.loadList()
        XCTAssertTrue(m.rows.isEmpty)
        XCTAssertNil(m.selection)
        XCTAssertNil(m.deletingSelected)
        XCTAssertEqual(m.room?.room.clearedSeq, 2)
        XCTAssertNil(m.replyTo)
        XCTAssertEqual(m.draft, "draft")
    }

    // ③ asked before the clearing, answered after

    func testAnswersComeLateTellNothingOfWhatIsGone() async throws {
        let service = Service()
        let topics = "GET /rooms/topics", attention = "GET /rooms/attention", room = "GET /rooms/r", list = "GET /rooms"
        await service.answer(topics, #"{"topics":[{"room":"r","n":1,"last":{"seq":1,"at":1,"text":"old","from":"you"}},{"room":"r","n":3,"last":{"seq":3,"at":3,"text":"new","from":"you"}}]}"#)
        await service.answer(attention, #"{"items":[{"room":"r","kind":"question","seq":1,"text":"old"},{"room":"r","kind":"question","seq":3,"text":"new"}]}"#)
        await service.answer(room, detail())
        await service.answer(list, #"{"rooms":[{"id":"r","name":"room","unread":2,"last":{"seq":2,"from":"alpha","text":"old too","at":1}}]}"#)
        await service.answer(Self.clear, Self.done)
        let m = try model(service)
        let paths = [topics, attention, room, list]
        for p in paths { await service.hold(p) }
        let late = [Task { await m.loadFollowed() }, Task { await m.loadAttention() }, Task { await m.loadRoom() }, Task { await m.loadList() }]
        for p in paths { try await until("\(p) asked") { await service.isWaiting(p) } }
        m.askClear(m.room!.room)
        m.clearMessages(try XCTUnwrap(m.clearing))
        try await until("emptied") { m.rows.isEmpty }
        for p in paths { await service.letGo(p) }
        for task in late { await task.value }
        try await settle()
        XCTAssertEqual(m.followed.map(\.n), [3])
        XCTAssertEqual(m.attention.map(\.seq), [3])
        XCTAssertTrue(m.rows.isEmpty)
        XCTAssertNil(m.rooms.first?.last)
        XCTAssertEqual(m.rooms.first?.unread, 0)
    }

    func testWhatWaitsOnTheUserOnOneNodeIsNotShownOnAnother() async throws {
        let a = Service(), attention = "GET /rooms/attention"
        await a.answer(attention, #"{"items":[{"room":"r","kind":"question","seq":3,"text":"on a"}]}"#)
        let m = try model(a)
        await m.loadAttention()
        XCTAssertEqual(m.attention.count, 1)
        await a.hold(attention)
        let late = Task { await m.loadAttention() }
        try await until("asked") { await a.isWaiting(attention) }
        m.reset()
        m.nodeId = "B"
        XCTAssertTrue(m.attention.isEmpty)
        await a.letGo(attention)
        await late.value
        XCTAssertTrue(m.attention.isEmpty)
    }

    /// The task stays without the topic it was talked in; topics and chains of answers begun before go.
    func testTheRoomAsItIsHeldIsClearedWhole() throws {
        let json = #"{"room":{"id":"r","name":"n","topic":"","paused":false,"lastSeq":5,"readSeq":5},"messages":[{"seq":2,"from":"you","to":[],"text":"x","at":1},{"seq":5,"from":"you","to":[],"text":"y","at":1}],"seats":[],"tasks":[{"n":1,"title":"t","state":"doing","by":"you","updatedAt":1,"topic":2},{"n":2,"title":"u","state":"doing","by":"you","updatedAt":1,"topic":5}]}"#
        let room = try JSONDecoder().decode(Room.self, from: Data(json.utf8)), now = room.cleared(upTo: 4)
        XCTAssertEqual(room.tasks.map(\.topic), [2, 5])
        XCTAssertEqual(now.tasks.map(\.topic), [nil, 5])
        XCTAssertEqual(now.messages.map(\.seq), [5])
        XCTAssertEqual(now.room.clearedSeq, 4)
        XCTAssertEqual(now.cleared(upTo: 3), now, "an earlier clearing takes nothing back")
    }

    /// A single recall is sent to the node it was tapped on, though the page goes to another before it leaves.
    func testARecallTappedJustBeforeTheNodeChangesGoesToItsOwn() async throws {
        let a = Service(), b = Service()
        let m = try model(a)
        m.askDelete(m.room!.messages[0])
        m.recall(try XCTUnwrap(m.deletingMessage))
        m.reset()
        m.nodeId = "B"
        m.client = { DaemonClient(port: 4712, transport: b) }
        try await until("sent to a") { await a.asked.contains("DELETE /rooms/r/messages/1") }
        try await settle()
        let toB = await b.asked
        XCTAssertFalse(toB.contains { $0.hasPrefix("DELETE") }, "\(toB)")
    }

    // ④ one at a time in a room

    func testOneAtATimeAndOnlyItsOwnAnswerLetsTheRoomGo() async throws {
        let service = Service()
        await service.answer(Self.delete, 409, #"{"error":"busy"}"#)
        await service.answer("DELETE /rooms/r/messages/1", #"{"ok":true,"rewound":[{"handle":"alpha","ok":false,"error":"no record"}]}"#)
        await service.hold("DELETE /rooms/r/messages/1")
        let m = try model(service), said = m.room!.messages
        // One message recalled holds the room as several do.
        m.askDelete(said[0])
        m.recall(try XCTUnwrap(m.deletingMessage))
        try await until("recalling") { await service.isWaiting("DELETE /rooms/r/messages/1") }
        XCTAssertTrue(m.isRecalling)
        m.select(said[1])
        XCTAssertNil(m.selection, "nothing is chosen meanwhile")
        m.selection = RoomSelection(said[1])
        m.askDeleteSelected(.delete)
        m.deleteSelected(try XCTUnwrap(m.deletingSelected))
        XCTAssertEqual(m.selection?.seqs, [2], "not sent: still chosen")
        m.askClear(m.room!.room)
        m.clearMessages(try XCTUnwrap(m.clearing))
        try await settle()
        let sent = await service.asked
        XCTAssertFalse(sent.contains(Self.delete) || sent.contains(Self.clear), "\(sent)")
        XCTAssertTrue(m.isRecalling)
        await service.letGo("DELETE /rooms/r/messages/1")
        try await until("let go") { !m.isRecalling }
        XCTAssertEqual(m.problem, "这些成员没能退回：@alpha：no record")
        // Refused: said, and still chosen; the room is free again.
        m.askDeleteSelected(.delete)
        m.deleteSelected(try XCTUnwrap(m.deletingSelected))
        try await until("refused") { m.problem == "没有删除：busy" }
        XCTAssertEqual(m.selection?.seqs, [2])
    }

    func testAnAnswerFromTheNodeLeftLetsNothingGoHere() async throws {
        let a = Service(), b = Service()
        for service in [a, b] {
            await service.answer("DELETE /rooms/r/messages/1", 409, #"{"error":"from \#(service === a ? "a" : "b")"}"#)
            await service.hold("DELETE /rooms/r/messages/1")
        }
        let m = try model(a), first = m.room!.messages[0]
        m.askDelete(first)
        m.recall(try XCTUnwrap(m.deletingMessage))
        try await until("asked of a") { await a.isWaiting("DELETE /rooms/r/messages/1") }
        m.reset()
        m.nodeId = "B"
        m.client = { DaemonClient(port: 4712, transport: b) }
        m.selected = "r"
        XCTAssertFalse(m.isRecalling)
        m.askDelete(first)
        m.recall(try XCTUnwrap(m.deletingMessage))
        try await until("asked of b") { await b.isWaiting("DELETE /rooms/r/messages/1") }
        await a.letGo("DELETE /rooms/r/messages/1")
        try await settle()
        XCTAssertTrue(m.isRecalling)
        XCTAssertFalse(m.problem?.contains("from a") ?? false)
        await b.letGo("DELETE /rooms/r/messages/1")
        try await until("let go") { !m.isRecalling }
    }

    // the message answered is gone (lead #4590)

    func testAnAnswerToAClearedMessageIsRefusedOnceAndItsWordsKept() async throws {
        let service = Service()
        await service.answer(Self.say, 409, #"{"error":"你回复的 #1 已随群消息一起清空。"}"#)
        let m = try model(service)
        m.send()
        try await until("refused") { !m.sending && m.problem != nil }
        try await settle()
        XCTAssertEqual(m.problem, "你回复的 #1 已随群消息一起清空。")
        XCTAssertEqual(m.draft, "draft")
        XCTAssertNil(m.replyTo)
        let sent = await service.asked.filter { $0 == Self.say }.count
        XCTAssertEqual(sent, 1)
    }

    func testAnotherRefusalKeepsTheQuoteAndSoDoesOneChangedSince() async throws {
        let service = Service()
        await service.answer(Self.say, 409, #"{"error":"正在退回"}"#)
        let m = try model(service)
        m.send()
        try await until("refused") { !m.sending && m.problem != nil }
        XCTAssertEqual(m.replyTo, 1)
        XCTAssertEqual(m.draft, "draft")
        await service.answer(Self.say, 409, #"{"error":"你回复的 #1 已随群消息一起清空。"}"#)
        await service.hold(Self.say)
        m.send()
        try await until("on its way") { await service.isWaiting(Self.say) }
        m.replyTo = 2
        m.draft = "other words"
        await service.letGo(Self.say)
        try await until("refused") { !m.sending }
        XCTAssertEqual(m.replyTo, 2)
        XCTAssertEqual(m.draft, "other words")
    }

    func testAMessageThatArrivedAsTheRoomWasClearedIsNotLeftInTheBox() async throws {
        let service = Service()
        await service.answer(Self.say, #"{"ok":true}"#)
        await service.hold(Self.say)
        await service.answer("GET /rooms", Self.list)
        let m = try model(service)
        m.send()
        try await until("on its way") { await service.isWaiting(Self.say) }
        await m.loadList()
        XCTAssertNil(m.replyTo)
        XCTAssertEqual(m.draft, "draft")
        await service.letGo(Self.say)
        try await until("sent") { !m.sending }
        XCTAssertEqual(m.draft, "")
    }

    // the auditor's (review #4639)

    func testAClearingAskedBeforeAnotherDevicesIsNotSentOverWhatWasSaidSince() async throws {
        let service = Service()
        let m = try model(service)
        m.askClear(m.room!.room)
        let confirm = try XCTUnwrap(m.clearing)
        let newer = #"{"room":{"id":"r","name":"room","topic":"","paused":false,"lastSeq":3,"readSeq":3,"cleared":{"at":2,"seq":2}},"messages":[{"seq":3,"from":"you","to":[],"text":"new","at":3}],"seats":[]}"#
        await service.answer("GET /rooms/r", newer)
        await m.loadRoom()
        XCTAssertEqual(m.room?.messages.map(\.seq), [3])
        XCTAssertNil(m.clearing)
        m.clearMessages(confirm)
        try await settle()
        let writes = await service.asked.filter { $0 == Self.clear }
        XCTAssertTrue(writes.isEmpty, "old confirmation sent \(writes)")
    }

    func testAClearingAskedOfAnotherRoomIsNotSent() async throws {
        let service = Service()
        let m = try model(service)
        m.askClear(m.room!.room)
        let confirm = try XCTUnwrap(m.clearing)
        m.selected = "other"
        m.clearMessages(confirm)
        try await settle()
        let writes = await service.asked.filter { $0 == Self.clear }
        XCTAssertTrue(writes.isEmpty, "old room confirmation sent \(writes)")
    }

    func testARecallWithNoWordFromTheNodeBetweenIsSaidToBeUnsure() async throws {
        let service = Service()
        let m = try model(service)
        await service.answer("DELETE /rooms/r/messages/1", 502, #"{"error":"peer cannot be reached: upstream timeout"}"#)
        m.askDelete(m.room!.messages[0])
        m.recall(try XCTUnwrap(m.deletingMessage))
        try await until("done") { !m.isRecalling }
        XCTAssertEqual(m.problem, RoomSelection.unsureBack)
    }

    func testARefusalNamingAnotherMessageKeepsTheQuote() async throws {
        let service = Service()
        let m = try model(service)
        await service.answer(Self.say, 409, #"{"error":"你回复的 #12 已随群消息一起清空。"}"#)
        m.send()
        try await until("not sending") { !m.sending }
        XCTAssertEqual(m.replyTo, 1)
        XCTAssertEqual(m.draft, "draft")
    }

    /// Cleared from another device while the request was on its way: refused by the service, what that one took goes, what
    /// was said since stays, and it is sent once (lead #4640).
    func testAClearingAnotherDeviceWasFirstInIsTakenAsThatOne() async throws {
        let service = Service()
        await service.answer(Self.clear, 409, #"{"error":"这个群刚刚已经清空过，没有再清","cleared":{"at":2,"seq":1}}"#)
        let m = try model(service)
        m.askClear(m.room!.room)
        m.clearMessages(try XCTUnwrap(m.clearing))
        try await until("refused") { m.problem != nil }
        try await settle()
        XCTAssertEqual(m.problem, "这个群刚刚已经清空过，没有再清")
        XCTAssertEqual(m.room?.messages.map(\.seq), [2])
        XCTAssertNil(m.replyTo)
        XCTAssertNil(m.clearing)
        let sent = await service.asked.filter { $0 == Self.clear }.count
        XCTAssertEqual(sent, 1)
    }

    // the auditor's (review #4646)

    func testAClearingRefusedTakesWhatIsGoneThoughNothingIsReadAgain() async throws {
        let service = Service(), m = try model(service)
        await service.answer(Self.clear, 409, #"{"error":"这个群刚刚已经清空过，没有再清","cleared":{"seq":2,"at":3}}"#)
        m.askClear(m.room!.room)
        m.clearMessages(try XCTUnwrap(m.clearing))
        try await until("sent") { await service.asked.contains(Self.clear) }
        try await settle()
        let bodies = await service.clearBodies
        XCTAssertEqual(bodies.count, 1)
        XCTAssertEqual(bodies.compactMap { try? JSONDecoder().decode([String: Int].self, from: $0)["after"] }, [0])
        XCTAssertNil(m.clearing)
        XCTAssertEqual(m.room?.room.clearedSeq, 2)
        XCTAssertTrue(m.rows.isEmpty)
        XCTAssertNil(m.replyTo)
        XCTAssertEqual(m.draft, "draft")
    }

    func testAClearingSaysHowFarItWasClearedAsItWasAsked() async throws {
        let service = Service(), m = try model(service)
        m.askClear(m.room!.room)
        let old = try XCTUnwrap(m.clearing)
        await service.answer("GET /rooms", Self.list)
        await m.loadList()
        XCTAssertNil(m.clearing)
        m.clearMessages(old)
        try await settle()
        let sent = await service.asked
        XCTAssertFalse(sent.contains(Self.clear))
        m.askClear(m.room!.room)
        let fresh = try XCTUnwrap(m.clearing)
        let newer = #"{"room":{"id":"r","name":"room","topic":"","paused":false,"lastSeq":3,"readSeq":3,"cleared":{"at":2,"seq":2}},"messages":[{"seq":3,"from":"you","to":[],"text":"new","at":3}],"seats":[]}"#
        await service.answer("GET /rooms/r", newer)
        await m.loadRoom()
        XCTAssertEqual(m.room?.messages.map(\.seq), [3])
        XCTAssertNotNil(m.clearing)
        m.clearMessages(fresh)
        try await until("sent") { await service.asked.contains(Self.clear) }
        let bodies = await service.clearBodies
        XCTAssertEqual(bodies.count, 1)
        XCTAssertEqual(bodies.compactMap { try? JSONDecoder().decode([String: Int].self, from: $0)["after"] }, [2])
    }
}
