import XCTest
@testable import AgentSwitchMac
@testable import AgentSwitchMacCore

/// A made-up service with a made-up room: 450 messages, those of an odd number alpha's, the rest beta's; the last page
/// of 200 in the room's answer. It pages, narrows, counts and deletes as the real one does.
private actor Service: HTTPTransport {
    private(set) var asked: [String] = []
    private(set) var deleted: [Set<Int>] = []
    var gone: Set<Int> = []
    var last = 450
    var old = false
    /// The list tells of all of it cleared.
    var clearedList = false
    func clearList() { clearedList = true }
    /// Which one is called alpha.
    var alpha = "m-1"
    func replaceAlpha() { alpha = "m-7" }
    /// As an older service tells of one: when it came in, and its terminal.
    var joined = 1, terminal = "t"
    func set(joined: Int, terminal: String) { self.joined = joined; self.terminal = terminal }
    /// The names of those in the room.
    var names = ["alpha", "beta"]
    func set(names: [String]) { self.names = names }
    /// Whose files were put back, of which rewind.
    private(set) var restored: [String] = []
    var rewound: Int64 = 1_766_400_000_001
    func rewindAgain() { rewound += 1 }
    var refuse: Int?
    /// The room itself does not answer.
    var down = false
    func set(down: Bool) { self.down = down }
    var most = 5000
    /// Simulates a daemon supporting `live=1` filtering (lead #4915).
    var live = false
    func set(live: Bool) { self.live = live }
    private var held: Set<String> = []
    private var waiting: [String: [CheckedContinuation<Void, Never>]] = [:]

    func set(old: Bool) { self.old = old }
    func set(most: Int) { self.most = most }
    func set(refuse: Int?) { self.refuse = refuse }
    func say(upTo n: Int) { last = n }
    func delete(_ n: Set<Int>) { gone.formUnion(n) }
    func hold(_ what: String) { held.insert(what) }
    /// Those asked from now on are answered; the ones waiting still wait.
    func pass(_ what: String) { held.remove(what) }
    func letGo(_ what: String) { held.remove(what); for w in waiting.removeValue(forKey: what) ?? [] { w.resume() } }
    func waits(_ what: String) -> Int { waiting[what]?.count ?? 0 }
    /// The first asked alone is answered; the rest, and those to come, wait.
    func letGoFirst(_ what: String) { waiting[what]?.removeFirst().resume() }
    func isWaiting(_ what: String) -> Bool { !(waiting[what] ?? []).isEmpty }

    /// What alpha said last.
    var quiet = Int.max
    func set(quiet n: Int) { quiet = n }
    private func who(_ n: Int) -> String { n % 2 == 1 && n <= quiet ? "alpha" : "beta" }
    private func message(_ n: Int) -> String {
        #"{"seq":\#(n),"from":"\#(who(n) == "alpha" ? names[0] : "beta")","to":["\#(n % 2 == 1 ? "beta" : "alpha")"],"text":"\#(gone.contains(n) ? "" : "m\(n)")","at":\#(n)\#(gone.contains(n) ? #","deleted":{"at":1,"by":"you"}"# : "")}"#
    }
    private func room() -> String {
        let seats = names.map { #"{"handle":"\#($0)","kind":"session","terminal":"\#(terminal)-\#($0)","joinedAt":\#(joined)\#(old ? "" : #","member":"\#($0 == "alpha" ? alpha : "m-2")""#),"addedBy":"you","canAdd":false,"byAgent":false,"muted":false,"state":"idle"\#($0 == "alpha" ? #","rewound":{"at":\#(rewound),"why":"recall","seq":3,"marked":false}"# : "")}"# }.joined(separator: ",")
        return #"{"room":{"id":"r","name":"room","topic":"","paused":false,"lastSeq":\#(last),"readSeq":\#(last)},"messages":[\#((max(1, last - 199)...last).map(message).joined(separator: ","))],"seats":[\#(seats)]}"#
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
        let q = Dictionary((url.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
        let what = "\(request.httpMethod ?? "GET") \(url.path)"
        asked.append(what + (url.query.map { "?" + $0 } ?? ""))
        var status = 200, body = "{}"
        let before = q["before"].flatMap(Int.init) ?? .max
        if q["from"] == "alpha" || what.hasSuffix("/seats/alpha/rewind/files"), !old, let of = q["member"], of != alpha {
            if held.contains(what) { await withCheckedContinuation { waiting[what, default: []].append($0) } }
            return (Data(#"{"error":"@alpha 已经不是刚才那位成员，请重新打开"}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 409, httpVersion: nil, headerFields: nil)!)
        }
        switch what {
        case "GET /rooms" where clearedList: body = #"{"rooms":[{"id":"r","name":"room","cleared":{"seq":450,"at":10}}]}"#
        case "GET /rooms": body = #"{"rooms":[{"id":"r","name":"room"}]}"#
        case "GET /rooms/r": if down { status = 503 } else { body = room() }
        case "GET /rooms/r/messages" where q["topic"] != nil:
            let n = Int(q["topic"]!)!
            body = #"{"messages":[\#((n...n + 3).map(message).joined(separator: ","))]}"#
        case "GET /rooms/r/messages":
            let liveOnly = live && !old && q["live"] == "1"
            let found = (1...last).filter { (q["from"] == nil || who($0) == q["from"]) && $0 < before && (!liveOnly || !gone.contains($0)) }.reversed().prefix(Int(q["limit"] ?? "50")!)
            body = #"{"messages":[\#(found.map(message).joined(separator: ","))]}"#
        case "GET /rooms/r/messages/numbers":
            if old { status = 404; body = "404 Not Found"; break }
            if q["from"] != nil, q["member"] == nil { status = 400; body = #"{"error":"member: which one"}"#; break }
            let after = q["after"].flatMap(Int.init) ?? 0
            let all = (1...last).filter { !gone.contains($0) && $0 > after && $0 < before && (q["from"] == nil || who($0) == q["from"]) }
            body = #"{"seqs":\#(Array(all.suffix(most))),"total":\#(all.count)}"#
        case "GET /rooms/r/seats/alpha/rewind/files":
            body = #"{"files":[{"path":"\#(alpha)-\#(rewound).swift","action":"restore","changed":false}]\#(old ? "" : #","rewound":\#(rewound)"#)}"#
        case "POST /rooms/r/seats/alpha/rewind/files":
            if !old, let of = q["rewound"], of != "\(rewound)" { status = 409; body = #"{"error":"@alpha 又退回过一次，请重新预览"}"#; break }
            restored.append("\(alpha)-\(rewound)")
            body = #"{"restored":[]}"#
        case "POST /rooms/r/messages/delete":
            let seqs = ((try! JSONSerialization.jsonObject(with: request.httpBody!)) as! [String: Any])["seqs"] as! [Int]
            deleted.append(Set(seqs))
            if let refuse { status = refuse; body = #"{"error":"不行"}"# } else { gone.formUnion(seqs); body = #"{"ok":true}"# }
        default: status = 503
        }
        if held.contains(what) { await withCheckedContinuation { waiting[what, default: []].append($0) } }
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

/// One member's messages alone, all of them chosen, and all from one to another (user #4742).
@MainActor
final class RoomsModelMemberTests: XCTestCase {
    private static let numbers = "GET /rooms/r/messages/numbers", page = "GET /rooms/r/messages", delete = "POST /rooms/r/messages/delete"

    private func model(_ service: Service) async throws -> RoomsModel {
        let m = RoomsModel()
        m.demo = true
        m.pinned = "r"
        m.client = { DaemonClient(port: 4711, transport: service) }
        m.selected = "r"
        m.demo = false
        await m.load()
        XCTAssertEqual(m.room?.messages.count, 200)
        return m
    }
    private func until(_ what: String, _ met: () async -> Bool) async throws {
        for _ in 0..<300 { if await met() { return }; try await Task.sleep(for: .milliseconds(10)) }
        XCTFail("never: \(what)")
    }
    private func settle() async throws { try await Task.sleep(for: .milliseconds(100)) }
    private func open(_ m: RoomsModel, _ who: String = "alpha") async throws {
        m.showOnly(who)
        try await until("read") { m.only?.isRead == true && (m.numbersThere != nil || m.only?.member == nil) }
    }
    private func odd(_ from: Int, _ to: Int) -> [Int] { (from...to).filter { $0 % 2 == 1 } }

    func testOneMembersPagesBackToTheFirst() async throws {
        let service = Service(), m = try await model(service)
        try await open(m)
        XCTAssertEqual(m.only?.messages.map(\.seq), odd(251, 449))
        XCTAssertEqual(m.only?.total, 225)
        await m.readOnlyEarlier()
        XCTAssertEqual(m.only?.messages.map(\.seq), odd(51, 449))
        await m.readOnlyEarlier()
        XCTAssertEqual(m.only?.messages.map(\.seq), odd(1, 449))
        XCTAssertEqual(m.only?.more, false)
        m.closeOnly()
        XCTAssertNil(m.only)
        XCTAssertEqual(m.rows.count, 200)
    }

    func testAllOfThemChosenAreTheOnesCountedThenAndDeletedByNumber() async throws {
        let service = Service(), m = try await model(service)
        try await open(m)
        m.selectAll()
        try await until("chosen") { m.selection != nil }
        XCTAssertEqual(m.selection?.seqs, odd(1, 449))
        // One more said as the question is up.
        m.askDeleteSelected(.delete)
        let asked = try XCTUnwrap(m.deletingSelected)
        XCTAssertEqual(asked.chosen.question(.delete), "删除这 225 条消息？")
        await service.say(upTo: 451)
        await m.load()
        try await until("read again") { m.only?.messages.last?.seq == 451 }
        XCTAssertEqual(m.selection?.count, 225)
        m.deleteSelected(asked)
        try await until("gone") { m.only?.messages.map(\.seq) == [451] && m.only?.total == 1 }
        let sent = await service.deleted
        XCTAssertEqual(sent, [Set(odd(1, 449))])
        XCTAssertNil(m.selection)
        XCTAssertEqual(m.only?.total, 1)
    }

    func testMoreThanTwoHundredAreNotRecalled() async throws {
        let service = Service(), m = try await model(service)
        try await open(m)
        m.selectAll()
        try await until("chosen") { m.selection != nil }
        let room = try XCTUnwrap(m.room)
        XCTAssertEqual(m.selection?.ways(in: room), [.delete, .tell])
        XCTAssertEqual(m.selection?.tooManyToRecall, true)
        var fewer = try XCTUnwrap(m.selection)
        fewer.leave { $0 > 399 }
        XCTAssertEqual(fewer.count, 200)
        XCTAssertEqual(fewer.ways(in: room), [.delete, .tell, .rewind])
        XCTAssertTrue(fewer.says(.rewind, in: room).contains("碰到过它们的成员都会退回"), "who read them is not known here")
    }

    func testMoreThanAreGivenAtOnceSaysSo() async throws {
        let service = Service(), m = try await model(service)
        await service.set(most: 50)
        try await open(m)
        m.selectAll()
        try await until("chosen") { m.selection != nil }
        XCTAssertEqual(m.selection?.seqs, odd(351, 449), "the newest of them")
        XCTAssertTrue(m.selection!.says(.delete, in: m.room!).hasPrefix("一共有 225 条"))
    }

    func testToHereAmongTheLoadedAsksNothing() async throws {
        let service = Service(), m = try await model(service)
        let said = m.room!.messages
        m.select(said[10])
        try await until("known") { m.numbersThere == true }
        let before = await service.asked.count
        XCTAssertFalse(m.canSelect(to: said[10]))
        m.select(to: said[15])
        XCTAssertEqual(m.selection?.seqs, Array(261...266))
        // Up from the same one, those chosen before kept.
        m.select(to: said[8])
        XCTAssertEqual(m.selection?.seqs, Array(259...266))
        let after = await service.asked.count
        XCTAssertEqual(before, after)
    }

    func testToHereRunsFromTheFirstChosenAndPastTheDeleted() async throws {
        let service = Service()
        await service.delete([264])
        let m = try await model(service), said = m.room!.messages
        m.select(said[10]); m.select(said[12])
        m.select(said[10])   // let go: the next one chosen is the first
        m.select(to: said[15])
        XCTAssertEqual(m.selection?.seqs, [263, 265, 266])
    }

    func testToHereFromOneThePageHasMovedPast() async throws {
        let service = Service(), m = try await model(service)
        m.select(m.room!.messages[0])
        try await until("known") { m.numbersThere == true }
        await service.delete([255])
        await service.say(upTo: 470)
        await m.load()
        XCTAssertEqual(m.room?.messages.first?.seq, 271)
        XCTAssertEqual(m.selection?.seqs, [251])
        m.select(to: m.room!.messages[4])
        try await until("chosen") { m.selection?.count ?? 0 > 1 }
        XCTAssertEqual(m.selection?.seqs, (251...275).filter { $0 != 255 })
        let asked = await service.asked
        XCTAssertTrue(asked.contains(Self.numbers + "?main=1&after=250&before=276"), "\(asked.suffix(3))")
    }

    func testToHereAcrossMoreThanAreGivenChangesNothing() async throws {
        let service = Service(), m = try await model(service)
        m.select(m.room!.messages[0])
        try await until("known") { m.numbersThere == true }
        await service.say(upTo: 470)
        await m.load()
        await service.set(most: 10)
        m.select(to: m.room!.messages[4])
        try await until("said") { m.problem != nil }
        XCTAssertEqual(m.selection?.seqs, [251], "not a part of what was asked")
        XCTAssertFalse(m.choosingMore)
    }

    /// One chosen that the page has moved past, and the numbers up to another on their way.
    private func reaching(_ service: Service) async throws -> RoomsModel {
        let m = try await model(service)
        m.select(m.room!.messages[0])
        try await until("known") { m.numbersThere == true }
        await service.say(upTo: 470)
        await m.load()
        await service.hold(Self.numbers)
        m.select(to: m.room!.messages[4])
        try await until("asked") { await service.isWaiting(Self.numbers) }
        return m
    }

    func testToHereIsLetGoWithTheOneItRunsFrom() async throws {
        let service = Service(), m = try await reaching(service)
        // Another chosen, the first let go: still choosing, from another one.
        m.select(m.room!.messages[9])
        m.selection?.leave { $0 == 251 }
        await service.letGo(Self.numbers)
        try await settle()
        XCTAssertEqual(m.selection?.seqs, [280])
        XCTAssertFalse(m.choosingMore)
    }

    func testAServiceSetBackMeanwhileSaysSo() async throws {
        let service = Service(), m = try await model(service)
        m.select(m.room!.messages[0])
        try await until("known") { m.numbersThere == true }
        await service.say(upTo: 470)
        await m.load()
        await service.set(old: true)
        m.select(to: m.room!.messages[4])
        try await until("said") { m.problem != nil }
        XCTAssertEqual(m.numbersThere, false)
        XCTAssertEqual(m.selection?.seqs, [251])
        XCTAssertFalse(m.canSelect(to: m.room!.messages[5]))
    }

    func testAnOlderServiceOffersWhatIsLoadedAlone() async throws {
        let service = Service()
        await service.set(old: true)
        let m = try await model(service)
        m.select(m.room!.messages[0])
        try await until("known") { m.numbersThere == false }
        XCTAssertTrue(m.canSelect(to: m.room!.messages[5]))
        await service.say(upTo: 470)
        await m.load()
        XCTAssertFalse(m.canSelect(to: m.room!.messages[5]))
        try await open(m)
        XCTAssertNil(m.only?.total)
        let asked = await service.asked
        XCTAssertFalse(asked.contains { $0.contains("member=") }, "it does not say which member it is")
        m.selectAll()
        await m.readOnlyEarlier(); await m.readOnlyEarlier()
        XCTAssertNil(m.selection)
        // Two hundred at most, as it takes.
        m.select(m.only!.messages[0])
        m.select(to: m.only!.messages[210])
        XCTAssertEqual(m.selection?.count, 1)
        XCTAssertTrue(m.problem?.contains("200") == true, m.problem ?? "")
        m.select(to: m.only!.messages[199])
        XCTAssertEqual(m.selection?.count, 200)
    }

    func testNumbersComeLateChooseNothing() async throws {
        let service = Service(), m = try await model(service)
        try await open(m)
        await service.hold(Self.numbers)
        // Another member's by now.
        m.selectAll()
        try await until("asked") { await service.isWaiting(Self.numbers) }
        m.showOnly("beta")
        await service.letGo(Self.numbers)
        try await until("beta") { m.only?.isRead == true }
        try await settle()
        XCTAssertNil(m.selection)
        XCTAssertFalse(m.choosingMore)
        // Cancelled meanwhile.
        m.select(m.only!.messages[0])
        await service.hold(Self.numbers)
        m.selectAll()
        try await until("asked") { await service.isWaiting(Self.numbers) }
        m.selection = nil
        await service.letGo(Self.numbers)
        try await settle()
        XCTAssertNil(m.selection)
        // The node left and come back to.
        await service.hold(Self.numbers)
        m.selectAll()
        try await until("asked") { await service.isWaiting(Self.numbers) }
        m.reset()
        m.selected = "r"
        await service.letGo(Self.numbers)
        try await settle()
        XCTAssertNil(m.selection)
        XCTAssertNil(m.only)
    }

    func testAPageOfAnotherMemberComeLateIsNotShown() async throws {
        let service = Service(), m = try await model(service)
        try await open(m)
        await service.hold(Self.page)
        let earlier = Task { await m.readOnlyEarlier() }
        try await until("asked") { await service.isWaiting(Self.page) }
        m.showOnly("beta")
        await service.letGo(Self.page)
        await earlier.value
        try await until("beta") { m.only?.isRead == true }
        try await settle()
        XCTAssertEqual(Set(m.only!.messages.map(\.from)), ["beta"])
        XCTAssertFalse(m.onlyReading)
    }

    func testTheNewestPageOfAnotherMemberComeLateChangesNothing() async throws {
        let service = Service(), m = try await model(service)
        await service.hold(Self.page)
        m.showOnly("alpha")
        try await until("asked") { await service.isWaiting(Self.page) }
        await service.pass(Self.page)
        try await open(m, "beta")
        let shown = m.only
        await service.letGo(Self.page)
        try await settle()
        XCTAssertEqual(shown?.messages.count, 100)
        XCTAssertEqual(m.only, shown)
    }

    func testAnotherByThatNameIsNotTheOneShown() async throws {
        // Told by the room read again; and, before it was, by the service as all are chosen, or one more page asked for.
        let ways: [(RoomsModel) async -> Void] = [{ await $0.load() }, { $0.selectAll() }, { await $0.readOnlyEarlier() }]
        for way in ways {
            let service = Service(), m = try await model(service)
            try await open(m)
            m.select(m.only!.messages[3])
            m.askDeleteSelected(.delete)
            XCTAssertNotNil(m.deletingSelected)
            await service.replaceAlpha()
            await way(m)
            try await until("left") { m.only == nil }
            XCTAssertNil(m.selection)
            XCTAssertNil(m.deletingSelected)
            XCTAssertEqual(m.problem, "@alpha 已经不是刚才那位成员，请重新打开")
            // Opened anew it is the one there now.
            try await until("read again") { m.room?.seat("alpha")?.member == "m-7" }
            try await open(m)
            XCTAssertEqual(m.only?.member, "m-7")
        }
    }

    func testANameChangedClosesTheViewOnAnOlderServiceToo() async throws {
        // It does not refuse: what the room says is all there is to go by.
        let service = Service()
        await service.set(old: true)
        let m = try await model(service)
        try await open(m)
        m.select(m.only!.messages[3])
        await service.set(names: ["alpha-2", "beta"])
        await m.load()
        XCTAssertNil(m.only)
        XCTAssertNil(m.selection)
        XCTAssertNotNil(m.problem)
    }

    func testAClickHeldWhileTheNameChangedHandsDoesNothing() async throws {
        let service = Service(), m = try await model(service)
        let onlyFrom = m.opensOnly(), card = m.opensCard(), mark = m.naming
        m.card = "alpha"
        m.select(m.room!.messages[0])
        m.askDeleteSelected(.delete)
        let sure = try XCTUnwrap(m.deletingSelected)
        m.askDelete(m.room!.messages[1])
        let one = try XCTUnwrap(m.deletingMessage)
        // Nothing said, a name changed hands alone.
        await service.replaceAlpha()
        await m.load()
        XCTAssertNil(m.card); XCTAssertNil(m.selection); XCTAssertNil(m.deletingSelected); XCTAssertNil(m.deletingMessage)
        onlyFrom("alpha"); card("alpha"); m.deleteSelected(sure); m.delete(one, tell: false)
        m.named(mark) { XCTFail("a button of the old card") }
        try await settle()
        XCTAssertNil(m.only); XCTAssertNil(m.card)
        let deleted = await service.deleted
        XCTAssertEqual(deleted, [])
        let asked = await service.asked
        XCTAssertFalse(asked.contains { $0.contains("from=") || $0.hasPrefix("DELETE") }, "\(asked)")
        // Drawn since, they do what they say.
        m.opensOnly()("alpha")
        XCTAssertEqual(m.only?.member, "m-7")
    }

    // 退代码 (review #4816, #4817)
    private static let files = "GET /rooms/r/seats/alpha/rewind/files"
    private func looking(_ service: Service) async throws -> (RoomsModel, RoomsModel.FilesBack) {
        let m = try await model(service)
        m.lookAtFilesBack("alpha")
        try await until("the files") { m.filesBack != nil }
        return (m, m.filesBack!)
    }

    func testFilesArePutBackOfTheMemberAndTheRewindShown() async throws {
        let service = Service(), (m, shown) = try await looking(service)
        m.putFilesBack(shown, force: true)
        try await until("put back") { await service.restored == ["m-1-1766400000001"] }
        XCTAssertNil(m.filesBack)
        let asked = await service.asked.filter { $0.contains("rewind/files") }
        XCTAssertEqual(asked, [Self.files + "?member=m-1", "POST /rooms/r/seats/alpha/rewind/files?member=m-1&rewound=1766400000001"])
    }

    func testFilesShownOfOneAreNotPutBackOfAnother() async throws {
        for old in [false, true] {
            let service = Service()
            await service.set(old: old)
            let (m, shown) = try await looking(service)
            await service.replaceAlpha()
            if old { await service.set(joined: 2, terminal: "u") }
            await m.loadRoom()
            XCTAssertNil(m.filesBack, "\(old)")
            XCTAssertNotNil(m.problem)
            m.putFilesBack(shown, force: false)
            try await settle()
            let asked = await service.asked
            XCTAssertFalse(asked.contains { $0.hasPrefix("POST") }, "\(asked)")
        }
    }

    func testFilesAreLookedAtOnceMoreAsTheyAreSent() async throws {
        // The room is left and come back to between the click and its own task: looked at as it is sent.
        let service = Service(), (m, shown) = try await looking(service)
        m.putFilesBack(shown, force: false)
        m.selected = nil
        m.selected = "r"
        try await settle()
        let restored = await service.restored
        XCTAssertEqual(restored, [])
    }

    func testFilesComeLateOfTheOneBeforeAreNotShown() async throws {
        let service = Service(), m = try await model(service)
        await service.hold(Self.files)
        m.lookAtFilesBack("alpha")
        try await until("held") { await service.isWaiting(Self.files) }
        await service.replaceAlpha()
        await m.loadRoom()
        await service.letGo(Self.files)
        try await settle()
        XCTAssertNil(m.filesBack)
        XCTAssertNotNil(m.problem)
    }

    func testTakenBackAgainSinceTheFilesShownAreNotPutBack() async throws {
        let service = Service(), (m, shown) = try await looking(service)
        await service.rewindAgain()
        m.putFilesBack(shown, force: false)
        try await until("said") { m.problem == "@alpha 又退回过一次，请重新预览" }
        try await settle()
        XCTAssertEqual(m.problem, "@alpha 又退回过一次，请重新预览")
        XCTAssertNil(m.filesBack)
        let restored = await service.restored
        XCTAssertEqual(restored, [])
        // Looked at again, it is the new one's.
        m.lookAtFilesBack("alpha")
        try await until("again") { m.filesBack != nil }
        XCTAssertEqual(m.filesBack?.files.first?.path, "m-1-1766400000002.swift")
    }

    func testFilesRefusedAsAnothersSayWhyAndAreNotShown() async throws {
        let service = Service(), m = try await model(service)
        await service.replaceAlpha()
        m.lookAtFilesBack("alpha")
        try await until("said") { m.problem == "@alpha 已经不是刚才那位成员，请重新打开" }
        try await until("read again") { m.room?.seat("alpha")?.member == "m-7" }
        XCTAssertNil(m.filesBack)
        m.lookAtFilesBack("alpha")
        try await until("the new one's") { m.filesBack?.member == "m-7" }
    }

    func testAnOlderServiceIsAskedWithoutEither() async throws {
        let service = Service()
        await service.set(old: true)
        let (m, shown) = try await looking(service)
        m.putFilesBack(shown, force: false)
        try await until("put back") { await service.restored.count == 1 }
        let asked = await service.asked.filter { $0.contains("rewind/files") }
        XCTAssertEqual(asked, [Self.files, "POST /rooms/r/seats/alpha/rewind/files"])
    }

    // The service set forward under an open page (review #4853, lead #4855)
    private func fileAsks(_ service: Service) async -> [String] { await service.asked.filter { $0.contains("rewind/files") } }

    func testAfterTheServiceIsUpdatedTheSameOnesFilesAreAskedForAgainByWhich() async throws {
        let service = Service()
        await service.set(old: true)
        let m = try await model(service)
        await service.set(old: false)
        m.lookAtFilesBack("alpha")
        try await until("the files") { m.filesBack != nil }
        let shown = try XCTUnwrap(m.filesBack)
        XCTAssertEqual(shown.member, "m-1")
        let asked = await fileAsks(service)
        XCTAssertEqual(asked, [Self.files, Self.files + "?member=m-1"])
        m.putFilesBack(shown, force: false)
        try await until("put back") { await service.restored == ["m-1-1766400000001"] }
    }

    func testAfterTheServiceIsUpdatedAnothersFilesAreNotShown() async throws {
        let service = Service()
        await service.set(old: true)
        let m = try await model(service)
        await service.set(old: false)
        await service.replaceAlpha()
        await service.set(joined: 2, terminal: "u")
        m.lookAtFilesBack("alpha")
        try await until("said") { m.problem != nil || m.filesBack != nil }
        try await settle()
        XCTAssertNil(m.filesBack)
        XCTAssertNotNil(m.problem)
        let asked = await fileAsks(service)
        XCTAssertEqual(asked, [Self.files])
    }

    func testAfterTheServiceIsUpdatedAndTheRoomNotReadNothingIsShown() async throws {
        let service = Service()
        await service.set(old: true)
        let m = try await model(service)
        await service.set(old: false)
        await service.set(down: true)
        m.lookAtFilesBack("alpha")
        try await until("said") { m.problem != nil || m.filesBack != nil }
        try await settle()
        XCTAssertNil(m.filesBack)
        XCTAssertNotNil(m.problem)
        let asked = await fileAsks(service)
        XCTAssertEqual(asked, [Self.files])
    }

    func testFilesShownByAnOlderServiceAreNotPutBackOfAnotherOnceItIsUpdated() async throws {
        for down in [false, true] {
            let service = Service()
            await service.set(old: true)
            let (m, shown) = try await looking(service)
            await service.set(old: false)
            await service.replaceAlpha()
            await service.set(joined: 2, terminal: "u")
            await service.set(down: down)
            m.putFilesBack(shown, force: true)
            try await settle()
            let restored = await service.restored
            XCTAssertEqual(restored, [], "\(down)")
            XCTAssertNil(m.filesBack)
            XCTAssertNotNil(m.problem)
        }
    }

    /// A look at the room asked before the update is answered while it is read again, and that fails: what was known
    /// before says nothing of who has the name now (review #4864).
    private func anEarlierLookAnswers(_ service: Service, _ m: RoomsModel, _ act: () -> Void) async throws {
        let room = "GET /rooms/r"
        await service.hold(room)
        let poll = Task { await m.loadRoom() }
        try await until("the look") { await service.waits(room) == 1 }
        await service.set(old: false)
        await service.replaceAlpha()
        await service.set(joined: 2, terminal: "u")
        await service.set(down: true)
        act()
        try await until("read again") { await service.waits(room) == 2 }
        await service.letGoFirst(room)
        await poll.value
        await service.letGo(room)
        try await until("said") { m.problem != nil || m.filesBack != nil }
        try await settle()
        XCTAssertNil(m.filesBack)
        XCTAssertNotNil(m.problem)
    }

    func testAnEarlierLookDoesNotStandForTheOneBeforeFilesArePutBack() async throws {
        let service = Service()
        await service.set(old: true)
        let (m, shown) = try await looking(service)
        try await anEarlierLookAnswers(service, m) { m.putFilesBack(shown, force: true) }
        let asked = await fileAsks(service)
        XCTAssertEqual(asked, [Self.files])
    }

    func testAnEarlierLookDoesNotStandForTheOneBeforeFilesAreShown() async throws {
        let service = Service()
        await service.set(old: true)
        let m = try await model(service)
        try await anEarlierLookAnswers(service, m) { m.lookAtFilesBack("alpha") }
        XCTAssertEqual(m.problem, "服务返回 503：{}", "why it was not read")
        let asked = await fileAsks(service)
        XCTAssertEqual(asked, [Self.files])
    }

    /// An older service refuses nothing: when it came in, its terminal and its rewind are each looked at (lead #4871).
    func testFilesAnOlderServiceShowedAreNotPutBackOnceAnyOfThemIsAnother() async throws {
        let changes: [(String, (Service) async -> Void)] = [
            ("rewound again", { await $0.rewindAgain() }),
            ("came in again", { await $0.set(joined: 2, terminal: "t") }),
            ("another terminal", { await $0.set(joined: 1, terminal: "u") }),
            ("updated", { await $0.set(old: false) }),
        ]
        for (what, change) in changes {
            let service = Service()
            await service.set(old: true)
            let (m, shown) = try await looking(service)
            await change(service)
            m.putFilesBack(shown, force: true)
            try await until("said: \(what)") { m.problem != nil }
            try await settle()
            let restored = await service.restored
            XCTAssertEqual(restored, [], what)
        }
    }

    // lead #4889, review #4890: polling sees an in-place service upgrade (`member` appears on the same sitting and
    // rewind) while the preview is open — closes the preview and says the service updated instead of blaming a rename.
    func testServiceUpgradeWhilePreviewOpenSaysServiceUpdated() async throws {
        let service = Service()
        await service.set(old: true)
        let (m, _) = try await looking(service)
        await service.set(old: false)
        await m.loadRoom()
        XCTAssertNil(m.filesBack)
        XCTAssertEqual(m.problem, "服务刚更新过，请重新打开")

        // Updated AND rewound again: not merely an upgrade.
        let service2 = Service()
        await service2.set(old: true)
        let (m2, _) = try await looking(service2)
        await service2.set(old: false)
        await service2.rewindAgain()
        await m2.loadRoom()
        XCTAssertNil(m2.filesBack)
        XCTAssertEqual(m2.problem, "群里有成员改了名字或换了人，请重新打开")
    }

    func testRewoundAgainWhileAnOlderServicesFilesWereOnTheirWay() async throws {
        // As the room had it when they were asked for: once more looked at, rather than the wrong ones put back.
        let service = Service()
        await service.set(old: true)
        let m = try await model(service)
        await service.hold(Self.files)
        m.lookAtFilesBack("alpha")
        try await until("held") { await service.isWaiting(Self.files) }
        await service.rewindAgain()
        await m.loadRoom()
        await service.letGo(Self.files)
        try await until("the files") { m.filesBack != nil }
        m.putFilesBack(m.filesBack!, force: true)
        try await until("said") { m.problem != nil }
        try await settle()
        let restored = await service.restored
        XCTAssertEqual(restored, [])
    }

    func testARowDrawnInAnotherViewDoesNothing() async throws {
        let service = Service(), m = try await model(service)
        let row = m.room!.messages[0]
        let choose = m.ofRow { m.select($0) }, delete = m.ofRow { m.askDelete($0) }
        try await open(m)
        choose(row); delete(row)
        XCTAssertNil(m.selection); XCTAssertNil(m.deletingMessage)
        let alone = m.only!.messages[0], chooseAlone = m.ofRow { m.select($0) }
        m.closeOnly()
        chooseAlone(alone)
        XCTAssertNil(m.selection)
        // The talk was left and come back to since: its rows are drawn anew.
        choose(row)
        XCTAssertNil(m.selection)
        let again = m.ofRow { m.select($0) }
        again(row)
        XCTAssertEqual(m.selection?.seqs, [row.seq])
        m.selection = nil
        await service.replaceAlpha()
        await m.loadRoom()
        again(row); delete(row)
        XCTAssertNil(m.selection); XCTAssertNil(m.deletingMessage)
    }

    // reviews #4829, #4837
    func testSomeLeftOutOfSelectAllItIsNotSaidHowManyEarlier() async throws {
        let service = Service(), m = try await model(service)
        await service.set(most: 50)
        try await open(m)
        await service.hold(Self.numbers)
        m.selectAll()
        try await until("asked") { await service.isWaiting(Self.numbers) }
        await service.delete([445])
        await m.load()
        await service.letGo(Self.numbers)
        try await until("chosen") { m.selection != nil }
        XCTAssertEqual(m.selection?.count, 49)
        XCTAssertNil(m.selection?.outOf)
    }

    func testToHereAmongTheLoadedLeavesOutOneReadAsDeletedInATopic() async throws {
        let service = Service(), m = try await model(service), said = m.room!.messages
        m.select(said.first { $0.seq == 301 }!)
        await service.delete([302])
        m.openTopic = 302
        try await until("read") { m.topicThread.contains { $0.seq == 302 && $0.deleted } }
        m.openTopic = nil
        m.select(to: said.first { $0.seq == 304 }!)
        XCTAssertEqual(m.selection?.seqs, [301, 303, 304])
    }

    func testOneClearedIsNotChosenNorAskedAbout() async throws {
        let service = Service(), m = try await model(service), row = m.room!.messages[1]
        await service.clearList()
        await m.loadList()
        XCTAssertEqual(m.room?.messages.count, 0)
        m.select(row); m.askDelete(row)
        XCTAssertNil(m.selection); XCTAssertNil(m.deletingMessage)
    }

    func testARoomReadBeforeAClearingStillSaysWhoseTheNamesAre() async throws {
        let service = Service(), m = try await model(service)
        try await open(m)
        await service.replaceAlpha()
        await service.hold("GET /rooms/r")
        let late = Task { await m.loadRoom() }
        try await until("held") { await service.isWaiting("GET /rooms/r") }
        await service.clearList()
        await m.loadList()
        await service.letGo("GET /rooms/r")
        await late.value
        XCTAssertEqual(m.room?.messages.count, 0)
        XCTAssertNil(m.only)
    }

    func testOneMoreInTheRoomChangesNothing() async throws {
        let service = Service(), m = try await model(service)
        try await open(m)
        m.select(m.only!.messages[3])
        let mark = m.naming
        await service.set(names: ["alpha", "beta", "gamma"])
        await m.load()
        XCTAssertEqual(m.naming, mark)
        XCTAssertNotNil(m.only); XCTAssertEqual(m.selection?.count, 1)
    }

    func testWhatASearchFoundUnderTheOldNamesIsNotKept() async throws {
        let service = Service(), m = try await model(service)
        await service.hold(Self.page)
        m.query = "m"
        m.searching = true
        let late = Task { await m.runSearch() }
        try await until("asked") { await service.isWaiting(Self.page) }
        await service.pass(Self.page)
        await service.set(names: ["alpha-2", "beta"])
        await m.load()
        try await until("searched again") { !m.found.isEmpty }
        let now = m.found
        XCTAssertTrue(now.contains { $0.from == "alpha-2" })
        await service.letGo(Self.page)
        await late.value
        XCTAssertEqual(m.found, now)
    }

    func testAMemberNotKnownYetIsNotAskedForByNameAlone() async throws {
        // Opened as an older service had it; the service is new by now, and the name perhaps another's.
        let service = Service()
        await service.set(old: true)
        let m = try await model(service)
        await service.set(old: false)
        m.select(m.room!.messages[0])
        try await until("known") { m.numbersThere == true }
        m.selection = nil
        try await open(m)
        XCTAssertFalse(m.canSelectAll)
        m.selectAll()
        m.select(m.only!.messages[5])
        try await settle()
        let asked = await service.asked
        XCTAssertFalse(asked.contains { $0.hasPrefix(Self.numbers) && $0.contains("from=") }, "\(asked)")
        await m.load()
        XCTAssertNil(m.only, "which one it was is not known")
        try await open(m)
        XCTAssertTrue(m.canSelectAll)
    }

    func testToHereStartsFromTheFirstStillThere() async throws {
        let service = Service(), m = try await model(service)
        let of = { (n: Int) in m.room!.messages.first { $0.seq == n }! }
        m.select(of(252)); m.select(of(280))
        await service.delete([252])
        await m.load()
        m.select(to: of(290))
        XCTAssertEqual(m.selection?.seqs, Array(280...290))
        // Deleted past the page, where the room does not say so: the service does.
        m.selection = nil
        m.select(of(255)); m.select(of(300))
        try await until("known") { m.numbersThere == true }
        await service.delete([255])
        await service.say(upTo: 470)
        await m.load()
        XCTAssertEqual(m.selection?.seqs, [255, 300], "not known here")
        m.select(to: of(310))
        try await until("said") { m.problem != nil }
        XCTAssertEqual(m.selection?.seqs, [300])
        m.select(to: of(310))
        XCTAssertEqual(m.selection?.seqs, Array(300...310))
    }

    func testTheFirstRefusalLeavesAtOnce() async throws {
        let service = Service(), m = try await model(service)
        try await open(m)
        m.select(m.only!.messages[3])
        await service.replaceAlpha()
        // What would be asked next does not come.
        await service.hold(Self.page)
        let asking = Task { await m.readOnly() }
        try await until("left") { m.only == nil }
        XCTAssertNil(m.selection)
        XCTAssertEqual(m.problem, "@alpha 已经不是刚才那位成员，请重新打开")
        let waits = await service.isWaiting(Self.page)
        XCTAssertFalse(waits)
        await service.letGo(Self.page)
        await asking.value
    }

    func testOnAnOlderServiceTheTimeAndTheTerminalTellThemApart() async throws {
        for (joined, terminal) in [(2, "t"), (1, "u")] {
            let service = Service()
            await service.set(old: true)
            let m = try await model(service)
            try await open(m)
            m.select(m.only!.messages[3])
            await m.load()
            XCTAssertNotNil(m.only, "the same one")
            await service.set(joined: joined, terminal: terminal)
            await m.load()
            XCTAssertNil(m.only)
            XCTAssertNil(m.selection)
        }
    }

    func testAStartDeletedIsNoStartOnceThePageHasMovedOn() async throws {
        let service = Service(), m = try await model(service)
        m.select(m.room!.messages[1]); m.select(m.room!.messages[49])
        XCTAssertEqual(m.selection?.seqs, [252, 300])
        try await until("known") { m.numbersThere == true }
        await service.delete([252])
        await m.load()
        await service.say(upTo: 600)
        await m.load()
        m.select(to: m.room!.messages[9])
        try await until("chosen") { m.selection?.count ?? 0 > 1 }
        XCTAssertEqual(m.selection?.seqs, Array(300...410))
        let asked = await service.asked
        XCTAssertFalse(asked.contains { $0.contains("after=251&before=411") })
    }

    func testAStartDeletedWhileTheNumbersAreOnTheirWayLetsThemGo() async throws {
        let service = Service(), m = try await model(service)
        try await open(m)
        m.select(m.only!.messages[50]); m.select(m.only!.messages[99])
        XCTAssertEqual(m.selection?.seqs, [351, 449])
        await service.say(upTo: 900)
        await m.readOnly()
        XCTAssertEqual(m.only?.messages.first?.seq, 701)
        await service.hold(Self.numbers)
        m.select(to: m.only!.messages[2])
        try await until("asked") { await service.isWaiting(Self.numbers) }
        await service.pass(Self.numbers)
        await service.delete([351])
        await m.readOnly()
        XCTAssertEqual(m.selection?.seqs, [449])
        XCTAssertFalse(m.choosingMore)
        await service.letGo(Self.numbers)
        try await settle()
        XCTAssertEqual(m.selection?.seqs, [449])
    }

    func testWhatIsLetGoWhileTheNumbersComeStaysSo() async throws {
        let service = Service(), m = try await model(service)
        try await open(m)
        m.select(m.only!.messages[1]); m.select(m.only!.messages[2])
        await service.hold(Self.numbers)
        m.selectAll()
        try await until("asked") { await service.isWaiting(Self.numbers) }
        m.select(m.only!.messages[2])
        await service.letGo(Self.numbers)
        try await settle()
        XCTAssertEqual(m.selection?.seqs, [253])
        XCTAssertFalse(m.choosingMore)
        // To here, another than its ends.
        m.closeOnly()
        m.select(m.room!.messages[0]); m.select(m.room!.messages[22])
        await service.say(upTo: 470)
        await m.load()
        await service.hold(Self.numbers)
        m.select(to: m.room!.messages[4])
        try await until("asked") { await service.isWaiting(Self.numbers) }
        m.select(m.room!.messages[2])
        await service.letGo(Self.numbers)
        try await settle()
        XCTAssertEqual(m.selection?.seqs, [251])
    }

    func testTheLastChosenDeletedGoesThoughTheTalkIsPastIt() async throws {
        for old in [false, true] {
            let service = Service()
            await service.set(old: old)
            let m = try await model(service)
            try await open(m)
            m.select(m.only!.messages.last!)
            await service.delete([449])
            await service.set(quiet: 449)
            await service.say(upTo: 700)
            await m.load()
            try await until("read") { m.only?.messages.last?.seq == 447 }
            XCTAssertNil(m.selection)
        }
    }

    func testARangeWhoseStartIsDeletedRunsFromTheNext() async throws {
        let service = Service(), m = try await model(service)
        m.select(m.room!.messages[0]); m.select(to: m.room!.messages[5])
        await service.delete([251])
        await m.load()
        XCTAssertEqual(m.selection?.anchor, 252)
        // Run upwards, the next is the one below its start.
        m.selection = nil
        m.select(m.room!.messages[9]); m.select(to: m.room!.messages[4])
        await service.delete([260])
        await m.load()
        XCTAssertEqual(m.selection?.anchor, 259)
        try await open(m)
        m.selectAll()
        try await until("all") { m.selection != nil }
        XCTAssertEqual(m.selection?.anchor, 1)
    }

    func testOverAKeptRoomNobodyIsReadBeforeTheRoomIs() async throws {
        for old in [false, true] {
            let service = Service()
            await service.set(old: old)
            let m = try await model(service)
            // Left and come back to: shown as it was kept, the service not answering.
            m.selected = nil
            await service.set(down: true)
            m.selected = "r"
            XCTAssertNotNil(m.room)
            m.showOnly("alpha")
            try await until("said") { m.onlyFailed != nil }
            try await settle()
            XCTAssertEqual(m.only?.isRead, false)
            XCTAssertFalse(m.canSelectAll)
            let asked = await service.asked
            XCTAssertFalse(asked.contains { $0.contains("from=") }, "\(asked)")
            // Retry: the same one, read.
            await service.set(down: false)
            await m.readOnly()
            try await until("read") { m.only?.isRead == true }
            XCTAssertNil(m.onlyFailed)
            // Another by now: left, never asked for by the name.
            m.selected = nil
            await service.set(down: true)
            m.selected = "r"
            m.showOnly("alpha")
            await service.replaceAlpha()
            await service.set(joined: 2, terminal: "u")
            let before = await service.asked.count
            await service.set(down: false)
            await m.load()
            XCTAssertNil(m.only)
            try await settle()
            let since = await service.asked.dropFirst(before)
            XCTAssertFalse(since.contains { $0.contains("from=") }, "\(since)")
        }
    }

    func testATopicReadUnderTheOldNamesIsReadAgain() async throws {
        let service = Service(), m = try await model(service)
        m.openTopic = 301
        try await until("read") { !m.topicThread.isEmpty }
        XCTAssertEqual(m.topicThread.first?.from, "alpha")
        await service.hold(Self.page)
        let late = Task { await m.loadTopic() }
        try await until("asked") { await service.isWaiting(Self.page) }
        await service.pass(Self.page)
        await service.set(names: ["alpha-2", "beta"])
        await m.load()
        try await until("read again") { !m.topicThread.isEmpty }
        XCTAssertEqual(m.topicThread.first?.from, "alpha-2")
        await service.letGo(Self.page)
        await late.value
        XCTAssertEqual(m.topicThread.first?.from, "alpha-2", "the page asked for before is not taken")
    }

    func testRefusedAndTheRoomNotAnsweringItStaysClosed() async throws {
        let service = Service(), m = try await model(service)
        try await open(m)
        m.select(m.only!.messages[3])
        await service.replaceAlpha()
        await service.set(down: true)
        await m.readOnly()
        try await settle()
        XCTAssertNil(m.only); XCTAssertNil(m.selection)
        // Opened again meanwhile, it waits for the room.
        let before = await service.asked.count
        m.showOnly("alpha")
        try await until("said") { m.onlyFailed != nil }
        let since = await service.asked.dropFirst(before)
        XCTAssertFalse(since.contains { $0.contains("from=") }, "\(since)")
    }

    func testOneKnownToBeDeletedIsNotChosenByALateClick() async throws {
        let service = Service(), m = try await model(service)
        let late = m.room!.messages[2]
        await service.delete([late.seq])
        await m.load()
        m.select(late)
        XCTAssertNil(m.selection)
        await service.say(upTo: 600)
        await m.load()
        m.select(late)
        XCTAssertNil(m.selection, "past the page too")
        try await open(m)
        // On an earlier page, where the numbers alone tell of it.
        await m.readOnlyEarlier()
        let row = m.only!.messages[3]
        await service.delete([row.seq])
        await m.readOnly()
        m.select(row)
        XCTAssertNil(m.selection)
    }

    func testWhatIsLeftOutIsSaidOfTheChoiceUntouchedAlone() async throws {
        let service = Service(), m = try await model(service)
        await service.set(most: 50)
        try await open(m)
        m.selectAll()
        try await until("chosen") { m.selection != nil }
        let room = try XCTUnwrap(m.room)
        XCTAssertTrue(m.selection!.says(.delete, in: room).contains("更早的 175 条没有选上，这次不会删"))
        let row = m.only!.messages.last!
        m.select(row)
        XCTAssertFalse(m.selection!.says(.delete, in: room).contains("更早的"))
        m.select(row)
        XCTAssertEqual(m.selection?.count, 50)
        XCTAssertFalse(m.selection!.says(.delete, in: room).contains("更早的"))
    }

    func testToHereOnOnesOwnJustSentHasWhatWasSaidBefore() async throws {
        let service = Service(), m = try await model(service)
        m.select(m.room!.messages.last!)
        // Another's #451 comes in before the answer to one's own, #452: neither is a row until both are.
        await service.say(upTo: 452)
        XCTAssertEqual(m.rows.last?.id, 450)
        await m.load()
        m.select(to: m.room!.messages.last!)
        try await until("chosen") { m.selection?.count ?? 0 > 1 }
        XCTAssertEqual(m.selection?.seqs, [450, 451, 452])
    }

    func testDeletedElsewhereGoesFromTheListAndTheChosen() async throws {
        let service = Service(), m = try await model(service)
        try await open(m)
        await m.readOnlyEarlier()
        m.select(m.only!.messages[0]); m.select(m.only!.messages[1])
        await service.delete([51])
        await service.say(upTo: 452)
        await m.load()
        try await until("told") { m.only?.messages.first?.seq == 53 }
        XCTAssertEqual(m.selection?.seqs, [53])
    }

    func testAPageOfDeletedOnesIsPassed() async throws {
        let service = Service()
        await service.delete(Set(odd(201, 449)))
        let m = try await model(service)
        try await open(m)
        try await until("found") { m.only?.messages.isEmpty == false }
        XCTAssertEqual(m.only?.messages.map(\.seq), odd(51, 199))
    }

    func testRefusedTheyAreStillChosenThereAndNotAfterLeaving() async throws {
        let service = Service(), m = try await model(service)
        await service.set(refuse: 409)
        try await open(m)
        m.selectAll()
        try await until("chosen") { m.selection != nil }
        m.askDeleteSelected(.delete)
        m.deleteSelected(try XCTUnwrap(m.deletingSelected))
        XCTAssertNil(m.selection)
        try await until("back") { m.selection?.count == 225 }
        await service.hold(Self.delete)
        m.askDeleteSelected(.delete)
        m.deleteSelected(try XCTUnwrap(m.deletingSelected))
        try await until("sent") { await service.isWaiting(Self.delete) }
        m.closeOnly()
        await service.letGo(Self.delete)
        try await settle()
        XCTAssertNil(m.selection, "all of a member's are not chosen in the talk")
    }

    func testWhatIsSentOrSearchedOrGoneToGoesBackToTheTalk() async throws {
        let service = Service(), m = try await model(service)
        for leave in [{ m.go(to: 300) }, { m.draft = "hi"; m.send() }, { m.searching = true }, { m.taskFilter = 1 }, { m.selected = nil }] as [() -> Void] {
            m.selected = "r"
            if m.room == nil { await m.load() }
            m.showOnly("alpha")
            XCTAssertNotNil(m.only)
            leave()
            XCTAssertNil(m.only)
        }
    }

    // lead #4915, #4925, #4940, #4944: live=1 returns a full page of non-deleted messages, infers deletions in range,
    // pulls earlier messages after heavy deletions, and 30 s `checkOnlyNumbers` removes older pages deleted elsewhere.
    func testOnlyViewWithLiveAnd30sNumbersCheck() async throws {
        let service = Service()
        await service.set(live: true)
        await service.delete(Set(odd(201, 449)))
        let m = try await model(service)
        try await open(m)
        // With live=1, first page directly fills 100 live messages odd(1, 199).
        XCTAssertEqual(m.only?.messages.map(\.seq), odd(1, 199))
        XCTAssertEqual(m.only?.total, 100)

        // Delete #199 (newest) and #5 (older) elsewhere, then run 30 s foreground check without a full room poll.
        await service.delete([5, 199])
        m.select(m.only!.messages.first { $0.seq == 5 }!)
        m.select(m.only!.messages.first { $0.seq == 7 }!)
        await m.checkOnlyNumbers()
        XCTAssertFalse(m.only?.messages.contains { $0.seq == 5 || $0.seq == 199 } == true)
        XCTAssertEqual(m.only?.total, 98)
        XCTAssertEqual(m.selection?.seqs, [7])
    }

    // user #4904 #3, #4907: main chat loads older pages before the latest 200 messages, survives room polls without
    // losing loaded history or creating gaps, marks older messages deleted, and resets on clear.
    func testMainTimelineLoadsOlderPagesBefore200AndSurvivesPolls() async throws {
        let service = Service(), m = try await model(service)
        XCTAssertEqual(m.room?.messages.first?.seq, 251)
        XCTAssertEqual(m.room?.messages.last?.seq, 450)
        XCTAssertTrue(m.canLoadOlder)
        XCTAssertFalse(m.olderAtStart)

        let added1 = await m.loadOlderMessages()
        XCTAssertEqual(added1, 100)
        XCTAssertEqual(m.room?.messages.first?.seq, 151)
        XCTAssertEqual(m.room?.messages.count, 300)
        XCTAssertTrue(m.canLoadOlder)

        // New messages arrive on the server; polling keeps 151..455 continuously with no gap.
        await service.say(upTo: 455)
        await m.loadRoom()
        XCTAssertEqual(m.room?.messages.map(\.seq), Array(151...455))
        XCTAssertEqual(m.rows.map(\.id), Array(151...455))

        // Load remaining pages down to seq 1.
        _ = await m.loadOlderMessages()
        XCTAssertEqual(m.room?.messages.first?.seq, 51)
        _ = await m.loadOlderMessages()
        XCTAssertEqual(m.room?.messages.first?.seq, 1)
        XCTAssertEqual(m.room?.messages.count, 455)
        XCTAssertTrue(m.olderAtStart)
        XCTAssertFalse(m.canLoadOlder)

        // Clear room up to #450 drops #1..#450 (including older history), keeps #451..#455, and stops loading older.
        await service.clearList()
        await m.loadList()
        XCTAssertEqual(m.room?.messages.map(\.seq), Array(451...455))
        XCTAssertFalse(m.canLoadOlder)
    }
}
