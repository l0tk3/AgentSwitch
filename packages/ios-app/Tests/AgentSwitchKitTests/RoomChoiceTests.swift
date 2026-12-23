import XCTest
@testable import AgentSwitchKit

/// One member's messages alone, all of them chosen, and 「选到这里」 (user #4742, lead #4744).
@MainActor
final class RoomChoiceTests: XCTestCase {
    /// A room's service: `web` says every number but those of `you` (multiples of ten); answers held while `hold`.
    private final class Mac: @unchecked Sendable {
        private let lock = NSLock()
        private var gone: Set<Int> = []
        private var waiting: [CheckedContinuation<Void, Never>] = []
        private var asked: [String] = []
        private var holding = false
        var last: Int
        var member = "m-old"
        let old: Bool
        let most: Int

        init(last: Int, old: Bool = false, most: Int = 5000) { self.last = last; self.old = old; self.most = most }
        var asks: [String] { lock.withLock { asked } }
        var held: Int { lock.withLock { waiting.count } }
        func hold(_ on: Bool = true) { lock.withLock { holding = on } }
        func letGo() { lock.withLock { holding = false; let w = waiting; waiting = []; return w }.forEach { $0.resume() } }
        func forgetAsks() { lock.withLock { asked = [] } }
        func delete(_ seqs: [Int]) { lock.withLock { gone.formUnion(seqs) } }

        static func from(_ n: Int) -> String { n % 10 == 0 ? "you" : "web" }

        func answer(_ request: URLRequest) async -> (Data, HTTPURLResponse) {
            let url = request.url!, q = Dictionary((URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
            let (text, status): (String, Int) = lock.withLock {
                asked.append("\(request.httpMethod ?? "") \(url.path)" + (url.query.map { "?" + $0 } ?? ""))
                let after = Int(q["after"] ?? "") ?? 0, before = Int(q["before"] ?? "") ?? .max
                let of = (1...max(last, 1)).filter { $0 <= last && $0 > after && $0 < before && (q["from"] == nil || Self.from($0) == q["from"]) }
                if !old, let who = q["member"], who != member { return (#"{"error":"@web 已经不是刚才那位成员，请重新打开"}"#, 409) }
                if request.httpMethod == "POST" { return (#"{"ok":true,"reached":[],"withdrawn":[]}"#, 200) }
                if url.path.hasSuffix("/numbers") {
                    if old { return ("", 404) }
                    let live = of.filter { !gone.contains($0) }
                    return (#"{"seqs":\#(Array(live.suffix(most))),"total":\#(live.count)}"#, 200)
                }
                let page = of.filter { old || q["live"] == nil || !gone.contains($0) }.suffix(Int(q["limit"] ?? "") ?? 200).reversed()
                return (#"{"messages":[\#(page.map { #"{"seq":\#($0),"from":"\#(Self.from($0))","text":"m\#($0)"\#(gone.contains($0) ? #","deleted":{"at":1,"by":"you"}"# : "")}"# }.joined(separator: ","))]}"#, 200)
            }
            if lock.withLock({ holding }) { await withCheckedContinuation { c in lock.withLock { waiting.append(c) } } }
            return (Data(text.utf8), httpResponse(url, status: status))
        }
    }

    private struct Transport: HTTPTransport {
        let mac: Mac
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) { await mac.answer(request) }
        func stream(_ request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) { throw APIError.unreachable }
    }

    private func api(_ mac: Mac) -> AgentSwitchAPI {
        AgentSwitchAPI(endpoints: FixedEndpoint(APIEndpoint(host: "192.168.1.5", port: 4713, kind: .lan)), transport: Transport(mac: mac), token: "t")
    }
    private func held(_ mac: Mac) async { for _ in 0..<2000 where mac.held == 0 { try? await Task.sleep(for: .milliseconds(1)) } }
    private func known(_ choice: RoomChoice) async { for _ in 0..<2000 where choice.numbered == nil { try? await Task.sleep(for: .milliseconds(1)) } }

    private func said(_ seqs: some Sequence<Int>, deleted: Set<Int> = []) -> [RoomMessage] {
        seqs.map { n in let m = RoomMessage(seq: n, from: Mac.from(n), to: ["api"], text: "m"); return deleted.contains(n) ? m.asDeleted() : m }
    }
    private func detail() throws -> RoomDetail {
        try JSONDecoder().decode(RoomDetail.self, from: Data(#"{"room":{"id":"r","name":"周末小组","lastSeq":9000},"seats":[{"handle":"you","kind":"user"},{"handle":"web","kind":"session","member":"m-old","joinedAt":7},{"handle":"api","kind":"session"}],"messages":[]}"#.utf8))
    }

    /// What a page has, changed under a choice.
    private final class Page { var shown: [RoomMessage] = []; var cleared: Int? }
    private func choice(_ page: Page, from: String? = nil) -> RoomChoice {
        let choice = RoomChoice(room: "r", member: from.map { RoomMember($0, in: try? detail()) })
        choice.shown = { page.shown }
        choice.cleared = { page.cleared }
        return choice
    }

    // MARK: 选到这里

    func testFromTheFirstTappedToHereEitherWay() async {
        let mac = Mac(last: 100), call = MacCall(api(mac), turn: MacTurn()), page = Page()
        page.shown = said(40...100, deleted: [62])
        let choice = choice(page)
        choice.begin(60, call: call)
        XCTAssertFalse(choice.reaches(60))
        XCTAssertTrue(choice.reaches(64))
        let down = await choice.select(to: 64, call: call)
        XCTAssertNil(down)
        XCTAssertEqual(choice.chosen, [60, 61, 63, 64], "one deleted is not chosen")
        XCTAssertFalse(choice.reaches(63), "all chosen already")
        _ = await choice.select(to: 58, call: call)
        XCTAssertEqual(choice.chosen, [58, 59, 60, 61, 63, 64], "from the first tapped, not from the last")
        // The first let go of: the next tapped is where it starts; none: nowhere.
        // What was brought in goes from the start to the other end (lead #4802).
        XCTAssertNil(choice.toggle(70))
        XCTAssertNil(choice.toggle(60))
        XCTAssertEqual(choice.first, 61)
        for n in [61, 63, 64] { XCTAssertNil(choice.toggle(n)) }
        XCTAssertEqual(choice.first, 59, "upwards: the nearest to the start")
        for n in [58, 59, 70] { XCTAssertNil(choice.toggle(n)) }
        XCTAssertNil(choice.first)
        await known(choice)
        XCTAssertEqual(mac.asks, ["GET /rooms/r/messages/numbers?main=1&after=0&before=1"], "all on the page: only whether it can is asked")
    }

    func testWhatIsNotOnThePageIsAskedOfTheService() async {
        let mac = Mac(last: 400), call = MacCall(api(mac), turn: MacTurn()), page = Page()
        page.shown = said(1...50)
        let choice = choice(page)
        choice.begin(48, call: call)
        await known(choice)
        // The page started over at the newest: #48 is chosen still, not on it.
        page.shown = said(300...400)
        XCTAssertEqual(choice.chosen, [48])
        XCTAssertTrue(choice.reaches(301))
        mac.delete([100])
        _ = await choice.select(to: 301, call: call)
        XCTAssertEqual(mac.asks.last, "GET /rooms/r/messages/numbers?main=1&after=48&before=301")
        XCTAssertEqual(choice.chosen, (48...301).filter { $0 != 100 })
    }

    func testAnOlderServiceKeepsToThePageAndTwoHundred() async {
        let mac = Mac(last: 900, old: true), call = MacCall(api(mac), turn: MacTurn()), page = Page()
        page.shown = said(1...300)
        let choice = choice(page, from: nil)
        choice.begin(1, call: call)
        await known(choice)
        XCTAssertEqual(choice.numbered, false)
        XCTAssertEqual(choice.most, 200)
        let long = await choice.select(to: 201, call: call)
        XCTAssertEqual(long, "这一段有 201 条，一次最多选 200 条")
        XCTAssertEqual(choice.chosen, [1], "none of it")
        _ = await choice.select(to: 200, call: call)
        XCTAssertEqual(choice.chosen.count, 200)
        XCTAssertEqual(choice.toggle(250), "一次最多选 200 条")
        page.shown = said(500...600)
        XCTAssertFalse(choice.reaches(510), "over what is not on the page: not offered")
        let member = self.choice(page, from: "web")
        member.begin(call: call)
        await known(member)
        XCTAssertFalse(member.offersAll)
    }

    /// Review #4760 ①: the user's own is drawn before what others said ahead of it is read.
    func testToTheUsersOwnJustSaidMissesNothingBetween() async throws {
        for old in [false, true] {
            let mac = Mac(last: 102, old: old), call = MacCall(api(mac), turn: MacTurn())
            let room = try JSONDecoder().decode(RoomDetail.self, from: Data(#"{"room":{"id":"r"},"messages":[{"seq":99,"from":"web","text":"x"},{"seq":100,"from":"web","text":"y"}]}"#.utf8))
            let timeline = RoomTimeline(detail: room), own = RoomMessage(seq: 102, from: "you", text: "mine")
            XCTAssertEqual(timeline.notYetRead([own]).map(\.seq), [102], "drawn")
            let choice = RoomChoice(room: "r")
            choice.shown = { timeline.shown }
            choice.begin(100, call: call)
            await known(choice)
            XCTAssertEqual(choice.reaches(102), !old, "an older service: not until it is read")
            _ = await choice.select(to: 102, call: call)
            XCTAssertEqual(choice.chosen, old ? [100] : [100, 101, 102])
        }
    }

    /// Review #4777 ②: #2 and #80 chosen, #2 deleted elsewhere.
    func testItStartsAtTheFirstTappedThatIsStillThere() async {
        let mac = Mac(last: 300), call = MacCall(api(mac), turn: MacTurn()), page = Page()
        page.shown = said(1...300)
        let choice = choice(page)
        choice.begin(2, call: call)
        XCTAssertNil(choice.toggle(80))
        page.shown = said(1...300, deleted: [2])
        XCTAssertEqual(choice.first, 80)
        _ = await choice.select(to: 90, call: call)
        XCTAssertEqual(choice.chosen, Array(80...90))
        XCTAssertEqual(choice.picks?.seqs, Set(80...90), "the deleted one is let go of")
        // Nor does it count among as many as go at once.
        var picks = RoomPicks(2)
        XCTAssertTrue(picks.add(3...201, in: said(1...300, deleted: [2]), most: 200))
        XCTAssertTrue(picks.toggle(250, in: said(1...300, deleted: [2]), most: 200))
        XCTAssertFalse(picks.toggle(251, in: said(1...300, deleted: [2]), most: 200))
        // All chosen are gone: nowhere to start.
        page.shown = said(1...300, deleted: Set(80...90).union([2]))
        XCTAssertNil(choice.first)
        XCTAssertFalse(choice.reaches(100))
    }

    /// Review #4793 ①, lead #4794: #2 deleted elsewhere, then the page it was on is let go of.
    func testOneDeletedStaysOutOnceItIsOffThePage() async {
        let mac = Mac(last: 500), call = MacCall(api(mac), turn: MacTurn()), page = Page()
        page.shown = said(1...200)
        let choice = choice(page)
        choice.begin(2, call: call)
        await known(choice)
        XCTAssertNil(choice.toggle(80))
        page.shown = said(1...200, deleted: [2])
        choice.heard(page.shown)
        page.shown = said(301...500)
        XCTAssertEqual(choice.first, 80)
        _ = await choice.select(to: 390, call: call)
        XCTAssertEqual(mac.asks.last, "GET /rooms/r/messages/numbers?main=1&after=80&before=390")
        XCTAssertEqual(choice.chosen, Array(80...390))
        // Deleted, all of them: the choosing ends. None chosen yet: it goes on.
        choice.heard(said(80...390, deleted: Set(80...390)))
        XCTAssertNil(choice.picks)
        choice.begin(call: call)
        choice.heard(said(80...390, deleted: Set(80...390)))
        XCTAssertNotNil(choice.picks)
    }

    /// Review #4793 ②, #4801: what is chosen changes while the numbers are on their way.
    func testNumbersAskedForBeforeOneWasDeletedAreNotAdded() async throws {
        let mac = Mac(last: 500), call = MacCall(api(mac), turn: MacTurn()), page = Page()
        page.shown = said([2, 81]) + said(451...500)
        let choice = choice(page, from: "web")
        choice.begin(2, call: call)
        await known(choice)
        XCTAssertNil(choice.toggle(81))
        for all in [false, true] {
            if all { XCTAssertNil(choice.toggle(82)) }
            page.shown = said([81, 82, 83])
            mac.hold()
            let late = Task { all ? await choice.selectAll(call: call) : await choice.select(to: 491, call: call) }
            await held(mac)
            XCTAssertNil(choice.toggle(455))
            choice.heard(said([all ? 82 : 2], deleted: [2, 82]))
            mac.letGo()
            _ = await late.value
            XCTAssertEqual(choice.chosen, [81])
            XCTAssertFalse(choice.reading)
        }
        // A box over what was chosen closes with it.
        XCTAssertNil(choice.toggle(83))
        choice.ask([81, 83], .delete, in: try detail(), call: call)
        XCTAssertNotNil(choice.asking)
        choice.heard(said([83], deleted: [83]))
        XCTAssertNil(choice.asking)
    }

    /// Review #4810: changed after all were chosen, which stay is not known; one read as deleted is not taken by a tap late.
    func testWhatStaysIsSaidOnlyOfAllAsTheyWereChosen() async throws {
        let mac = Mac(last: 100, most: 60), call = MacCall(api(mac), turn: MacTurn()), page = Page()
        page.shown = said((1...100).filter { $0 % 10 != 0 })
        let choice = choice(page, from: "web")
        choice.begin(call: call)
        await known(choice)
        func says() throws -> String {
            choice.ask(choice.chosen, .delete, in: try detail(), call: call)
            defer { choice.asking = nil }
            return try XCTUnwrap(choice.asking).says
        }
        _ = await choice.selectAll(call: call)
        XCTAssertTrue(try says().contains("更早的 30 条没有选上"))
        XCTAssertNil(choice.toggle(99))
        XCTAssertNil(choice.toggle(1))
        XCTAssertTrue(try says().hasPrefix("删除选中的 60 条？"))
        XCTAssertFalse(try says().contains("更早的"))
        // One gone while they were on their way.
        choice.selectNone()
        choice.heard(said([98], deleted: [98]))
        _ = await choice.selectAll(call: call)
        XCTAssertEqual(choice.chosen.count, 59)
        XCTAssertFalse(try says().contains("更早的"))
        // Added alone, as many still go at once.
        var picks = RoomPicks()
        picks.all([5, 6], left: 4)
        XCTAssertTrue(picks.add([7], in: [], most: 60))
        XCTAssertEqual(picks.left, 0)
    }

    func testATapOnOneKnownToBeDeletedTakesNothing() async {
        let mac = Mac(last: 100), call = MacCall(api(mac), turn: MacTurn()), page = Page()
        page.shown = said([2, 80], deleted: [2])
        let choice = choice(page)
        choice.begin(2, call: call)
        XCTAssertNil(choice.picks)
        choice.begin(80, call: call)
        XCTAssertNil(choice.toggle(2))
        XCTAssertEqual(choice.picks?.seqs, [80])
        choice.heard(page.shown)
        page.shown = said([80])
        XCTAssertNil(choice.toggle(2))
        XCTAssertEqual(choice.picks?.seqs, [80], "off the page too")
        // Read as deleted in a topic, the room's own copy not read again yet (review #4837).
        page.shown = said(78...84)
        choice.heard(said([82], deleted: [82]))
        _ = await choice.select(to: 84, call: call)
        XCTAssertEqual(choice.chosen, [80, 81, 83, 84])
        // Cleared (lead #4830): a tap of before takes nothing, nor begins.
        page.cleared = 82
        page.shown = said([83, 84])
        choice.cleared(upTo: 82)
        XCTAssertNil(choice.toggle(80))
        XCTAssertEqual(choice.chosen, [83, 84])
        choice.end()
        choice.begin(80, call: call)
        XCTAssertNil(choice.picks)
    }

    /// All chosen, from the oldest; nothing more to bring in between them, though the oldest is not on the page.
    func testAfterAllItStartsAtTheOldest() async {
        let mac = Mac(last: 500), call = MacCall(api(mac), turn: MacTurn()), page = Page()
        page.shown = said((451...500).filter { $0 % 10 != 0 })
        let choice = choice(page, from: "web")
        choice.begin(call: call)
        await known(choice)
        _ = await choice.selectAll(call: call)
        XCTAssertEqual(choice.first, 1)
        XCTAssertFalse(choice.reaches(455))
        XCTAssertTrue(choice.reaches(501), "said since")
        XCTAssertNil(choice.toggle(1))
        XCTAssertEqual(choice.first, 2)
    }

    // MARK: 全选

    /// Review #4760 ②, #4763: `web` left and another took the name, or it was renamed; the phone has not heard yet.
    func testAnotherOfTheSameNameIsNotChosenForIt() async throws {
        let mac = Mac(last: 500), call = MacCall(api(mac), turn: MacTurn()), page = Page()
        page.shown = said(451...500)
        let choice = choice(page, from: "web")
        choice.begin(499, call: call)
        await known(choice)
        mac.member = "m-new"
        let said = await choice.selectAll(call: call)
        XCTAssertEqual(mac.asks.last, "GET /rooms/r/messages/numbers?from=web&member=m-old")
        XCTAssertNil(said, "the page says it as it closes")
        XCTAssertEqual(choice.refused, "@web 已经不是刚才那位成员，请重新打开")
        XCTAssertTrue(choice.picks == nil && choice.asking == nil && !choice.reading)
        choice.begin(499, call: call)
        XCTAssertNil(choice.picks, "nothing is chosen on it again")
        // Seen in the room's next read, the page closes; its name alone does not say who it is.
        let d = try detail()
        let web = RoomMember("web", in: d)
        XCTAssertTrue(web.isStill(in: d))
        let decode = { (seats: String) in try JSONDecoder().decode(RoomDetail.self, from: Data(#"{"room":{"id":"r"},"seats":[\#(seats)]}"#.utf8)) }
        XCTAssertTrue(web.isStill(in: try decode(#"{"handle":"web","kind":"session","member":"m-old","terminal":"t2","joinedAt":7,"left":9}"#)), "left, the name nobody's")
        XCTAssertFalse(web.isStill(in: try decode(#"{"handle":"web-2","kind":"session","member":"m-old","joinedAt":7},{"handle":"web","kind":"session","member":"m-new","joinedAt":7}"#)), "the same millisecond")
        XCTAssertFalse(web.isStill(in: try decode(#"{"handle":"site","kind":"session","member":"m-old","joinedAt":7}"#)), "renamed")
        // A service from before the number: by when it sat down and its terminal, and it is not asked with one.
        let was = RoomMember("web", in: try decode(#"{"handle":"web","kind":"session","terminal":"t1","joinedAt":7}"#))
        XCTAssertEqual(was.query.map(\.name), ["from"])
        XCTAssertTrue(was.isStill(in: try decode(#"{"handle":"web","kind":"session","terminal":"t1","joinedAt":7,"member":"m-old"}"#)), "updated since")
        XCTAssertFalse(was.isStill(in: try decode(#"{"handle":"web","kind":"session","terminal":"t2","joinedAt":7}"#)))
    }

    /// Lead #4780: a tap held from before, done after the names changed.
    func testATapFromBeforeTheNamesChangedDoesNothing() async throws {
        let mac = Mac(last: 500), call = MacCall(api(mac), turn: MacTurn()), page = Page()
        page.shown = said(451...500)
        let choice = choice(page)
        // One message's box, then several chosen: both of before.
        choice.ask([499], in: try detail(), call: call)
        let one = try XCTUnwrap(choice.asking)
        choice.asking = nil
        choice.begin(499, call: call)
        await known(choice)
        choice.ask([499], .delete, in: try detail(), call: call)
        let several = try XCTUnwrap(choice.asking)
        mac.hold()
        page.shown = said(481...500)
        choice.asking = nil
        XCTAssertNil(choice.toggle(490))
        XCTAssertNil(choice.toggle(499))
        page.shown = said(495...500)
        let far = Task { await choice.select(to: 498, call: call) }
        await held(mac)
        choice.moved()
        mac.letGo()
        _ = await far.value
        XCTAssertTrue(choice.picks == nil && choice.asking == nil && !choice.reading)
        let deeds = RoomDeeds { _, _ in }
        XCTAssertNil(choice.confirm(one, .delete, with: deeds))
        XCTAssertNil(choice.confirm(several, .delete, with: deeds))
        XCTAssertFalse(mac.asks.contains { $0.hasPrefix("POST") || $0.hasPrefix("DELETE") })
    }

    /// Review #4785: opened from what the phone kept of an older service, the name another's by now.
    func testNoNumbersByTheNameAlone() async throws {
        let mac = Mac(last: 500), call = MacCall(api(mac), turn: MacTurn()), page = Page()
        page.shown = said(451...500)
        let decode = { (seat: String) in try JSONDecoder().decode(RoomDetail.self, from: Data(#"{"room":{"id":"r"},"seats":[\#(seat)]}"#.utf8)) }
        let kept = try decode(#"{"handle":"web","kind":"session","terminal":"t1","joinedAt":7}"#)
        for old in [false, true] {
            let choice = RoomChoice(room: "r", member: RoomMember("web", in: kept))
            choice.shown = { page.shown }
            choice.begin(499, call: call)
            let n = await choice.count(call)?.total
            XCTAssertNil(n)
            XCTAssertFalse(choice.offersAll || choice.reaches(3))
            XCTAssertEqual(mac.asks, [], "nothing asked by the name")
            choice.know(old ? kept : try decode(#"{"handle":"web","kind":"session","terminal":"t1","joinedAt":7,"member":"m-old"}"#))
            let m = await choice.count(call)?.total
            XCTAssertEqual(m, old ? nil : 450)
            XCTAssertEqual(choice.offersAll, !old)
            XCTAssertEqual(mac.asks.isEmpty, old)
            XCTAssertTrue(mac.asks.allSatisfy { $0.contains("from=web&member=m-old") }, "\(mac.asks)")
            if old { XCTAssertEqual(choice.numbered, false); XCTAssertTrue(choice.reaches(455), "what is on the page, still") } else { mac.forgetAsks() }
        }
        // Another by the time the room is read: not taken for it.
        let choice = RoomChoice(room: "r", member: RoomMember("web", in: kept))
        choice.know(try decode(#"{"handle":"web","kind":"session","terminal":"t2","joinedAt":7,"member":"m-new"}"#))
        XCTAssertNil(choice.member?.member)
    }

    /// With its box open: how many there are is asked again, and refused.
    func testTheBoxClosesOnceTheNameIsAnothers() async throws {
        let mac = Mac(last: 500), call = MacCall(api(mac), turn: MacTurn()), page = Page()
        page.shown = said(451...500)
        let choice = choice(page, from: "web")
        choice.begin(499, call: call)
        await known(choice)
        choice.ask([499], .delete, in: try detail(), call: call)
        XCTAssertNotNil(choice.asking)
        mac.member = "m-new"
        let n = await choice.count(call)?.total
        XCTAssertNil(n)
        XCTAssertTrue(choice.asking == nil && choice.picks == nil && choice.refused != nil)
    }

    func testAllOfAMembersAreThoseCountedThen() async throws {
        let mac = Mac(last: 1000), turn = MacTurn(), call = MacCall(api(mac), turn: turn), page = Page()
        page.shown = said((951...1000).filter { $0 % 10 != 0 })
        let choice = choice(page, from: "web")
        choice.begin(call: call)
        await known(choice)
        XCTAssertEqual(choice.chosen, [])
        mac.hold()
        let all = Task { await choice.selectAll(call: call) }
        await held(mac)
        XCTAssertTrue(choice.reading)
        XCTAssertNil(choice.toggle(951))
        XCTAssertEqual(choice.chosen, [], "nothing chosen while they are read")
        // Said after the service counted them; one deleted here meanwhile.
        mac.last = 1005
        page.shown = said((951...1005).filter { $0 % 10 != 0 }, deleted: [955])
        mac.letGo()
        _ = await all.value
        XCTAssertEqual(choice.chosen, (1...1000).filter { $0 % 10 != 0 && $0 != 955 })

        // The box says how many, and just these go.
        choice.ask(choice.chosen, .delete, in: try detail(), call: call)
        let asked = try XCTUnwrap(choice.asking)
        XCTAssertTrue(asked.says.hasPrefix("删除选中的 899 条？"), asked.says)
        page.shown += said([1006])
        let deeds = RoomDeeds { _, _ in }
        await choice.confirm(asked, .delete, with: deeds)?.value
        XCTAssertEqual(deeds.of("r")?.seqs, (1...1000).filter { $0 % 10 != 0 && $0 != 955 })
        XCTAssertEqual(deeds.of("r")?.done, true)
    }

    func testMoreThanGoAtOnceAreSaid() async throws {
        let mac = Mac(last: 100, most: 60), call = MacCall(api(mac), turn: MacTurn()), page = Page()
        page.shown = said((81...100).filter { $0 % 10 != 0 })
        let choice = choice(page, from: "web")
        choice.begin(call: call)
        await known(choice)
        _ = await choice.selectAll(call: call)
        XCTAssertEqual(choice.picks?.left, 30)
        XCTAssertEqual(choice.chosen.count, 60)
        XCTAssertEqual(choice.chosen.last, 99, "the newest")
        choice.ask(choice.chosen, .tell, in: try detail(), call: call)
        XCTAssertTrue(try XCTUnwrap(choice.asking).says.contains("更早的 30 条没有选上"))
    }

    func testMoreThanTwoHundredAreNotRecalled() throws {
        let d = try detail(), many = said(1...201)
        XCTAssertTrue(RoomPicks.offers(.recall, Array(many.prefix(200)), in: d))
        XCTAssertFalse(RoomPicks.offers(.recall, many, in: d))
        XCTAssertFalse(RoomPicks.offers(.recall, Array(many.prefix(150)), unseen: 51, in: d))
        XCTAssertTrue(RoomPicks.offers(.delete, many, in: d))
        XCTAssertTrue(RoomPicks.offers(.tell, [], unseen: 1, in: d))
    }

    func testARecallSaysThatOthersMayGoBackForWhatIsNotLoaded() throws {
        let call = MacCall(api(Mac(last: 1)), turn: MacTurn())
        let asked = try XCTUnwrap(RoomAsking([], unseen: [3, 4], from: "web", kind: .recall, in: try detail(), clearedUpTo: nil, call: call))
        XCTAssertEqual(asked.back, ["web"], "who said them, at least")
        XCTAssertEqual(asked.seqs, [3, 4])
        XCTAssertTrue(asked.says.contains("其中 2 条还没加载出来，收到或读过它们的成员也会退回"))
        let main = try XCTUnwrap(RoomAsking([], unseen: [3, 4], kind: .recall, in: try detail(), clearedUpTo: nil, call: call))
        XCTAssertFalse(main.says.contains("没有成员需要退回"))
    }

    // MARK: what changed while the numbers were on their way

    func testNumbersThatComeLateGoNowhere() async {
        let mac = Mac(last: 500), turn = MacTurn(), call = MacCall(api(mac), turn: turn), page = Page()
        page.shown = said(451...500)
        let choice = choice(page, from: "web")
        choice.begin(call: call)
        await known(choice)

        // Given up, and begun again with one of its own.
        mac.hold()
        let first = Task { await choice.selectAll(call: call) }
        await held(mac)
        choice.end()
        choice.begin(452, call: call)
        mac.letGo()
        _ = await first.value
        XCTAssertEqual(choice.chosen, [452])
        XCTAssertFalse(choice.reading)

        // Cleared meanwhile: those up to there are not chosen, and the choosing they were for has ended.
        mac.hold()
        let second = Task { await choice.selectAll(call: call) }
        await held(mac)
        page.cleared = 480
        page.shown = said(481...500)
        choice.cleared(upTo: 480)
        mac.letGo()
        _ = await second.value
        XCTAssertNil(choice.picks)

        // Another Mac.
        choice.begin(490 + 1, call: call)
        mac.hold()
        let third = Task { await choice.selectAll(call: call) }
        await held(mac)
        turn.next()
        mac.letGo()
        _ = await third.value
        XCTAssertEqual(choice.chosen, [491])
        XCTAssertFalse(choice.reading)
    }

    func testAClearingHeardOfElsewhereIsWeighedToo() async {
        let mac = Mac(last: 500), call = MacCall(api(mac), turn: MacTurn()), page = Page()
        page.shown = said(451...500)
        let choice = choice(page, from: "web")
        choice.begin(call: call)
        await known(choice)
        page.cleared = 490
        _ = await choice.selectAll(call: call)
        XCTAssertEqual(choice.chosen, [491, 492, 493, 494, 495, 496, 497, 498, 499])
    }

    func testOthersChosenSinceTheBoxOpenedSendNothing() async throws {
        let mac = Mac(last: 500), call = MacCall(api(mac), turn: MacTurn()), page = Page()
        page.shown = said(451...500)
        let choice = choice(page)
        choice.begin(451, call: call)
        choice.ask([451, 452], .delete, in: try detail(), call: call)
        XCTAssertNil(choice.asking, "not what is chosen")
        choice.ask([451], .delete, in: try detail(), call: call)
        let asked = try XCTUnwrap(choice.asking)
        XCTAssertNil(choice.toggle(452))
        XCTAssertNil(choice.confirm(asked, .delete, with: RoomDeeds { _, _ in }))
        XCTAssertFalse(mac.asks.contains { $0.hasPrefix("POST") || $0.hasPrefix("DELETE") })
    }

    // MARK: one member's page

    /// A page the Mac has said the room to.
    private func known(_ handle: String) throws -> RoomOnly {
        let only = RoomOnly(room: "r", member: RoomMember(handle, in: try detail()))
        only.know(try detail())
        return only
    }

    /// Review #4803, lead #4804: opened from what the phone kept of an older service — `web` is another's by now.
    func testNothingIsReadBeforeTheMacSaysWhoHasTheName() async throws {
        let decode = { (seat: String) in try JSONDecoder().decode(RoomDetail.self, from: Data(#"{"room":{"id":"r"},"seats":[\#(seat)]}"#.utf8)) }
        let kept = try decode(#"{"handle":"web","kind":"session","terminal":"t1","joinedAt":7}"#)
        let mac = Mac(last: 160), api = api(mac)
        func opened() async throws -> RoomOnly {
            let only = RoomOnly(room: "r", member: RoomMember("web", in: kept))
            let came = try await only.read(api, lastSeq: 160) { true }
            XCTAssertFalse(came || only.loaded || only.known)
            XCTAssertTrue(only.messages.isEmpty && only.isBehind(160))
            return only
        }
        // Another's: never read.
        let gone = try await opened()
        gone.know(try decode(#"{"handle":"web","kind":"session","terminal":"t2","joinedAt":7}"#))
        try await gone.read(api, lastSeq: 160) { true }
        XCTAssertTrue(gone.messages.isEmpty && !gone.known)
        XCTAssertEqual(mac.asks, [])
        // Still its, on an older service: by the name; on a newer one by its number.
        let old = try await opened()
        old.know(kept)
        try await old.read(api, lastSeq: 160) { true }
        XCTAssertEqual(old.messages.count, 100)
        let new = try await opened()
        new.know(try decode(#"{"handle":"web","kind":"session","terminal":"t1","joinedAt":7,"member":"m-old"}"#))
        try await new.read(api, lastSeq: 160) { true }
        XCTAssertEqual(mac.asks, ["GET /rooms/r/messages?from=web&live=1&limit=100", "GET /rooms/r/messages?from=web&member=m-old&live=1&limit=100"])
    }

    func testAMembersMessagesPageByPage() async throws {
        let mac = Mac(last: 300), api = api(mac), only = try known("web")
        let web = { (range: ClosedRange<Int>) in range.filter { $0 % 10 != 0 } }
        XCTAssertTrue(only.isBehind(300))
        try await only.read(api, lastSeq: 300) { true }
        XCTAssertEqual(only.messages.map(\.seq), Array(web(1...300).suffix(100)))
        XCTAssertFalse(only.atStart || only.isBehind(300))
        XCTAssertTrue(only.isBehind(301))
        let above = try await only.readAbove(api) { true }
        XCTAssertEqual(above, true)
        _ = try await only.readAbove(api) { true }
        XCTAssertEqual(only.messages.map(\.seq), web(1...300))
        XCTAssertTrue(only.atStart)
        // A few more; one deleted here stays away, though the Mac has not deleted it yet.
        mac.last = 305
        only.deleted([299])
        try await only.read(api, lastSeq: 305) { true }
        XCTAssertEqual(only.messages.map(\.seq), web(1...305).filter { $0 != 299 })
        // More than come at once: a gap would be left, so the page starts over from them.
        mac.last = 900
        try await only.read(api, lastSeq: 900) { true }
        XCTAssertEqual(only.messages.map(\.seq), Array(web(1...900).suffix(50)))
        XCTAssertFalse(only.atStart)
        // Another Mac by the time it came.
        mac.last = 910
        try await only.read(api, lastSeq: 910) { false }
        XCTAssertEqual(only.messages.last?.seq, 899)
    }

    /// User #4907: the deleted are not on the page, however the service gives them; one that knows of no `live` gives them
    /// with the others, and the page goes by what it gave for where it ends.
    func testTheDeletedAreNotOnAMembersPage() async throws {
        for old in [false, true] {
            let mac = Mac(last: 400, old: old), api = api(mac), only = try known("web")
            let web = (1...400).filter { $0 % 10 != 0 }
            // The newest two pages and more, but one.
            var gone = Set(web.suffix(230)); gone.remove(395)
            mac.delete(Array(gone))
            try await only.read(api, lastSeq: 400) { true }
            XCTAssertTrue(only.messages.contains { $0.seq == 395 })
            while !only.atStart { let more = try await only.readAbove(api) { true }; XCTAssertNotNil(more) }
            XCTAssertEqual(only.messages.map(\.seq), web.filter { !gone.contains($0) }, "old \(old)")
        }
    }

    /// A whole page of them: the next is read at once, not "no messages".
    func testAPageOfDeletedOnesIsNotTheEnd() async throws {
        let web = (1...400).filter { $0 % 10 != 0 }
        let mac = Mac(last: 400, old: true), api = api(mac), only = try known("web")
        mac.delete(Array(web.suffix(250)))
        try await only.read(api, lastSeq: 400) { true }
        XCTAssertEqual(mac.asks.count, 3)
        XCTAssertEqual(only.messages.map(\.seq), Array(web.prefix(110).suffix(50)))
        XCTAssertFalse(only.atStart || only.isSeeking)
        // All there were on the page deleted here: those above come.
        only.deleted(only.messages.map(\.seq))
        XCTAssertTrue(only.isSeeking && only.isBehind(400))
        try await only.read(api, lastSeq: 400) { true }
        XCTAssertEqual(only.messages.map(\.seq), Array(web.prefix(60)))
        // None left at all: then it is the end.
        mac.delete(web)
        let none = try known("web")
        try await none.read(api, lastSeq: 400) { true }
        XCTAssertTrue(none.messages.isEmpty && none.atStart && !none.isSeeking)
    }

    /// The page read while the one above it is on its way, a page exactly full, the newest deleted: those there stay.
    func testThoseThatStandAreNotTakenForDeleted() async throws {
        let web = (1...400).filter { $0 % 10 != 0 }
        let mac = Mac(last: 400), api = api(mac), only = try known("web")
        try await only.read(api, lastSeq: 400) { true }
        mac.hold()
        let late = Task { try await only.read(api, lastSeq: 400) { true } }
        await held(mac)
        mac.letGo()
        _ = try await only.readAbove(api) { true }
        _ = try await late.value
        XCTAssertEqual(only.messages.map(\.seq), Array(web.suffix(200)))
        // Fifty come, up to the very first of them; the newest gone.
        mac.delete([399])
        try await only.read(api, lastSeq: 400) { true }
        XCTAssertEqual(only.messages.map(\.seq), Array(web.suffix(200).dropLast()))
        XCTAssertEqual(only.gone, [399])
        // As many as a page holds, and no more.
        let few = Mac(last: 111), one = try known("web")
        XCTAssertEqual((1...111).filter { $0 % 10 != 0 }.count, 100)
        try await one.read(self.api(few), lastSeq: 111) { true }
        XCTAssertFalse(one.atStart)
        let above = try await one.readAbove(self.api(few)) { true }
        XCTAssertEqual(above, false)
        XCTAssertTrue(one.atStart && one.messages.count == 100 && one.gone.isEmpty)
        // An older service does not say whose: what it leaves out is not taken for deleted.
        let old = RoomOnly(room: "r", member: RoomMember("web", in: nil)), plain = try JSONDecoder().decode(RoomDetail.self, from: Data(#"{"room":{"id":"r"},"seats":[]}"#.utf8))
        old.know(plain)
        try await old.read(api, lastSeq: 400) { true }
        XCTAssertFalse(old.messages.isEmpty)
        let had = old.messages
        mac.delete([398])
        try await old.read(api, lastSeq: 400) { true }
        XCTAssertEqual(old.messages, had)
    }

    /// Review #4944: most of what was read deleted elsewhere, the newest page reaches further up than what was read: those
    /// join on, and the page knows where it ends.
    func testManyDeletedElsewhereBringTheEarlierOnes() async throws {
        // `left`: how many stay in all, of which the last is the first that was read. The page asks for 50.
        for (last, left) in [(140, 27), (400, 60), (400, 200)] {
            let web = (1...last).filter { $0 % 10 != 0 }
            let mac = Mac(last: last), api = api(mac), only = try known("web")
            try await only.read(api, lastSeq: last) { true }
            XCTAssertFalse(only.atStart)
            let top = try XCTUnwrap(only.messages.first?.seq)
            let stay = Array(web.filter { $0 <= top }.suffix(left))
            mac.delete(web.filter { !stay.contains($0) })
            let changed = try await only.read(api, lastSeq: last) { true }
            XCTAssertTrue(changed)
            XCTAssertEqual(only.messages.map(\.seq), Array(stay.suffix(50)))
            XCTAssertEqual(only.atStart, stay.count < 50)
            while !only.atStart { let more = try await only.readAbove(api) { true }; XCTAssertNotNil(more) }
            XCTAssertEqual(only.messages.map(\.seq), stay)
        }
        // None left at all: the end, not a page still to be read.
        let mac = Mac(last: 400), api = api(mac), only = try known("web")
        try await only.read(api, lastSeq: 400) { true }
        mac.delete(Array(1...400))
        try await only.read(api, lastSeq: 400) { true }
        XCTAssertTrue(only.messages.isEmpty && only.atStart && !only.isSeeking)
        // The page above on its way meanwhile: let go of, nothing twice.
        let web = (1...400).filter { $0 % 10 != 0 }, busy = Mac(last: 400), it = self.api(busy), one = try known("web")
        try await one.read(it, lastSeq: 400) { true }
        busy.hold()
        let late = Task { try await one.readAbove(it) { true } }
        await held(busy)
        busy.delete(Array(web.suffix(99)))
        busy.letGo()
        try await one.read(it, lastSeq: 400) { true }
        _ = try await late.value
        while !one.atStart { _ = try await one.readAbove(it) { true } }
        XCTAssertEqual(one.messages.map(\.seq), Array(web.dropLast(99)))
    }

    /// Deleted elsewhere while the page is open: gone from it, and from those chosen.
    func testOneDeletedElsewhereLeavesTheMembersPage() async throws {
        for old in [false, true] {
            let mac = Mac(last: 300, old: old), api = api(mac), only = try known("web")
            try await only.read(api, lastSeq: 300) { true }
            let had = only.messages.map(\.seq)
            // As the room's read says it.
            XCTAssertTrue(only.note(said([296], deleted: [296])))
            XCTAssertEqual(only.messages.map(\.seq), had.filter { $0 != 296 })
            // As the member's own does: left out, or said to be deleted. One further up than it reaches is left as it is.
            let far = had[3]
            mac.delete([296, 298, 299, far])
            let changed = try await only.read(api, lastSeq: 300) { true }
            XCTAssertTrue(changed)
            XCTAssertEqual(only.messages.map(\.seq), had.filter { ![296, 298, 299].contains($0) })
            XCTAssertEqual(only.gone, [296, 298, 299])
            let page = Page(), choice = choice(page, from: "web")
            page.shown = only.messages
            choice.begin(297, call: nil)
            _ = choice.toggle(far)
            choice.heard(deleted: [297])
            XCTAssertEqual(choice.chosen, [far])
            // The numbers say of that one too; of none said since they were asked for, nor before the first they have.
            let there = had.filter { ![296, 298, 299, far].contains($0) }
            only.counted(RoomNumbers(seqs: Array(there.dropFirst(10).dropLast()), total: 267), asked: there.dropLast().last)
            XCTAssertEqual(only.messages.map(\.seq), had.filter { ![296, 298, 299].contains($0) })
            only.counted(RoomNumbers(seqs: Array(there.dropLast()), total: there.count - 1), asked: there.dropLast().last)
            XCTAssertEqual(only.messages.map(\.seq), there)
            // All of them: an empty page says so.
            mac.delete(Array(1...300))
            only.again()
            try await only.read(api, lastSeq: 300) { true }
            if old { only.counted(RoomNumbers(seqs: []), asked: only.newest); try await only.read(api, lastSeq: 300) { true } }
            XCTAssertTrue(only.messages.isEmpty && !only.isSeeking, "old \(old)")
        }
    }

    func testNoPageOfAnotherOfTheSameNameIsTaken() async throws {
        let mac = Mac(last: 300), api = api(mac), only = try known("web")
        try await only.read(api, lastSeq: 300) { true }
        XCTAssertEqual(mac.asks.last, "GET /rooms/r/messages?from=web&member=m-old&live=1&limit=100")
        let had = only.messages
        mac.member = "m-new"
        mac.last = 305
        // Of another Mac by the time it came: nothing of this one's member.
        try await only.read(api, lastSeq: 305) { false }
        XCTAssertNil(only.refused)
        let above = try await only.readAbove(api) { true }
        XCTAssertNil(above)
        XCTAssertEqual(only.refused, "@web 已经不是刚才那位成员，请重新打开")
        let asks = mac.asks.count
        try await only.read(api, lastSeq: 305) { true }
        XCTAssertEqual(mac.asks.count, asks, "nothing more is asked")
        XCTAssertEqual(only.messages, had)
    }

    func testAPageAskedForBeforeAClearingIsLetGoOf() async throws {
        let mac = Mac(last: 300), api = api(mac), only = try known("web")
        try await only.read(api, lastSeq: 300) { true }
        mac.hold()
        let late = Task { try await only.readAbove(api) { true } }
        await held(mac)
        only.cleared(250)
        mac.letGo()
        let above = try await late.value
        XCTAssertNil(above)
        XCTAssertEqual(only.messages.first?.seq, 251)
        XCTAssertTrue(only.atStart)
        // Cleared up to one above all that is on the page: whether more are between is not known.
        let other = try known("web")
        try await other.read(api, lastSeq: 300) { true }
        other.cleared(5)
        XCTAssertFalse(other.atStart)
        while !other.atStart { _ = try await other.readAbove(api) { true } }
        XCTAssertEqual(other.messages.first?.seq, 6)
    }

    func testAServiceThatGivesOthersTooIsNotShownAsTheMembers() async throws {
        let only = try known("nobody-said")
        struct Everyone: HTTPTransport {
            func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) { (Data(#"{"messages":[{"seq":2,"from":"web","text":"x"},{"seq":1,"from":"nobody-said","text":"y"}]}"#.utf8), httpResponse(request.url, status: 200)) }
            func stream(_ request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) { throw APIError.unreachable }
        }
        let api = AgentSwitchAPI(endpoints: FixedEndpoint(APIEndpoint(host: "192.168.1.5", port: 4713, kind: .lan)), transport: Everyone(), token: "t")
        try await only.read(api, lastSeq: 2) { true }
        XCTAssertTrue(only.unsupported && only.messages.isEmpty)
    }
}
