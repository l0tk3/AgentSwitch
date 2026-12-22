import XCTest
@testable import AgentSwitchMacCore

/// The menu bar's Live Activity (assistant-v0 §4): `GET /live` decoded, and when the card opens and closes by itself.
final class LiveActivityTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_790_000_000)

    private func row(_ id: String, waiting: Bool = false, ask: LiveSnapshot.Ask? = nil, at: TimeInterval = 0) -> LiveSnapshot.Row {
        LiveSnapshot.Row(id: id, title: id, step: "", startedAt: t0.addingTimeInterval(at), needsYou: waiting, ask: ask)
    }

    private func snap(_ rows: [LiveSnapshot.Row], ended: [LiveSnapshot.End] = [], at: TimeInterval) -> LiveSnapshot {
        LiveSnapshot(rows: rows, ended: ended, now: t0.addingTimeInterval(at))
    }

    private func end(_ id: String, ok: Bool = true, at: TimeInterval) -> LiveSnapshot.End {
        LiveSnapshot.End(id: id, title: id, line: "done", ok: ok, at: t0.addingTimeInterval(at))
    }

    private let perm = LiveSnapshot.Ask.decide(id: "p1", tool: "Bash", target: "npm test", place: "~/Projects/web")

    /// `GET /live` is read every second while there is something to follow (a timer on the capsule, a mark that may
    /// change), every three while there is nothing: an open terminal doing nothing, the service not answering.
    func testLiveIsReadLessOftenWhileNothingIsUnderWay() {
        XCTAssertEqual(LivePace.interval(after: snap([row("t1")], at: 0)), .seconds(1))
        XCTAssertEqual(LivePace.interval(after: snap([row("k1", waiting: true)], at: 0)), .seconds(1))
        XCTAssertEqual(LivePace.interval(after: snap([], ended: [end("t9", at: -5)], at: 0)), .seconds(1), "a result still on the capsule")
        XCTAssertEqual(LivePace.interval(after: LiveSnapshot(rows: [], open: 3, now: t0)), .seconds(3), "terminals open, none at work")
        XCTAssertEqual(LivePace.interval(after: snap([], at: 0)), .seconds(3))
        XCTAssertEqual(LivePace.interval(after: nil), .seconds(3), "no answer")
    }

    func testDecodesTheDaemonsAnswer() throws {
        let json = """
        {"rows":[
          {"id":"k1","kind":"terminal","title":"fix-login","step":"Bash: npm test","model":"Claude Code","agent":"claude-code","startedAt":1790000002000,"needsYou":true,
           "ask":{"kind":"permission","id":"p1","tool":"Bash","target":"npm test","where":"~/Projects/web"}},
          {"id":"t2","kind":"task","title":"清理旧构建","step":"要删掉吗？","model":null,"agent":null,"startedAt":1790000000000,"needsYou":true,
           "ask":{"kind":"question","id":"a2","questionId":"q0","text":"要删掉吗？","options":["删掉","保留"],"answerable":true}},
          {"id":"t3","kind":"task","title":"整理下载目录","step":"交给 DeepSeek Flash","model":"DeepSeek Flash","agent":null,"startedAt":1789999990000,"needsYou":false,"ask":null}],
         "running":1,"waiting":2,"ended":[{"kind":"task","id":"t9","taskId":"t9","title":"总结","line":"好了","ok":true,"at":1789999999000},
           {"kind":"terminal","id":"k1","title":"fix-login","line":"rate_limit: You have hit your limit","ok":false,"at":1789999998000}],"now":1790000010000}
        """
        // A service that still lists the old dispatch's tasks: only the terminals are read, and counted.
        let s = try JSONDecoder().decode(LiveSnapshot.self, from: Data(json.utf8))
        XCTAssertEqual(s.rows.map(\.id), ["k1"])
        XCTAssertEqual(s.rows[0].ask, perm)
        XCTAssertEqual(s.rows[0].startedAt, t0.addingTimeInterval(2))
        XCTAssertEqual(s.ended, [LiveSnapshot.End(id: "k1", title: "fix-login", line: "rate_limit: You have hit your limit", ok: false, at: t0.addingTimeInterval(-2))])
        XCTAssertEqual(s.now, t0.addingTimeInterval(10))
        XCTAssertEqual([s.running, s.waiting], [0, 1])
    }

    /// What the service sends once it has no tasks: the same keys, the terminals alone, its own counts kept.
    func testDecodesAnAnswerOfTerminalsAlone() throws {
        let json = #"{"rows":[{"id":"k2","kind":"terminal","title":"web","step":"Edit a.ts","startedAt":1790000000000,"needsYou":false,"ask":null}],"running":1,"waiting":0,"ended":[],"tasks":[],"approvals":[],"open":2,"now":1790000010000}"#
        let s = try JSONDecoder().decode(LiveSnapshot.self, from: Data(json.utf8))
        XCTAssertEqual(s.rows.map(\.id), ["k2"])
        XCTAssertNil(s.rows[0].ask)
        XCTAssertEqual([s.running, s.waiting, s.open], [1, 0, 2])
        XCTAssertEqual(try JSONDecoder().decode(LiveSnapshot.self, from: Data(#"{"rows":[],"ended":[]}"#.utf8)).rows, [])
    }

    func testWhatWaitsWhenTheAppStartsIsKnownAlready() {
        var p = LivePresenter()
        XCTAssertNil(p.receive(snap([row("k1", waiting: true, ask: perm)], ended: [end("t9", at: 0)], at: 1), at: t0))
        XCTAssertFalse(p.isOpen)
        XCTAssertTrue(p.visible)
        XCTAssertEqual(p.look, .waiting)
        XCTAssertEqual(p.trail, .word("Waiting", waiting: true), "a service that says no word: the state's")
    }

    func testTheCapsuleSaysWhatTheOneRowIsDoingAsThePhoneDoes() throws {
        // `GET /live` rows carry `doing` (2026-10-03): the capsule's word instead of a clock.
        let json = #"{"rows":[{"id":"k1","kind":"terminal","title":"fix-login","step":"运行 npm test","doing":"Run","model":"Claude Code","agent":"claude-code","startedAt":0,"needsYou":false,"ask":null}],"running":1,"waiting":0,"ended":[],"open":1,"now":0}"#
        var p = LivePresenter()
        p.receive(try JSONDecoder().decode(LiveSnapshot.self, from: Data(json.utf8)), at: t0)
        XCTAssertEqual(p.trail, .word("Run", waiting: false))
        let asks = json.replacingOccurrences(of: #""doing":"Run""#, with: #""doing":"Allow?""#).replacingOccurrences(of: #""needsYou":false"#, with: #""needsYou":true"#)
            .replacingOccurrences(of: #""running":1,"waiting":0"#, with: #""running":0,"waiting":1"#)
        p.receive(try JSONDecoder().decode(LiveSnapshot.self, from: Data(asks.utf8)), at: t0)
        XCTAssertEqual(p.trail, .word("Allow?", waiting: true))
    }

    func testANewRequestOpensTheCardAndSoundsItClosesOnceAnswered() {
        var p = LivePresenter()
        p.receive(snap([row("t1")], at: 0), at: t0)
        XCTAssertFalse(p.isOpen)
        XCTAssertEqual(p.look, .busy)
        XCTAssertEqual(p.receive(snap([row("k1", waiting: true, ask: perm, at: 5), row("t1")], at: 5), at: t0), .needsYou)
        XCTAssertEqual(p.opener, .request)
        XCTAssertEqual(p.trail, .tally(waiting: 1, running: 1))
        XCTAssertNil(p.receive(snap([row("k1", waiting: true, ask: perm, at: 5), row("t1")], at: 6), at: t0), "the same request: no second sound")
        p.receive(snap([row("t1")], at: 7), at: t0)
        XCTAssertFalse(p.isOpen, "answered: the card it opened closes")
    }

    func testACardTheUserOpenedStaysOpenAndAClosedRequestDoesNotReopen() {
        var p = LivePresenter()
        p.receive(snap([row("t1")], at: 0), at: t0)
        p.toggle()
        XCTAssertEqual(p.opener, .user)
        p.receive(snap([row("k1", waiting: true, ask: perm), row("t1")], at: 1), at: t0)
        XCTAssertEqual(p.opener, .user)
        p.receive(snap([row("t1")], at: 2), at: t0)
        XCTAssertEqual(p.opener, .user)
        p.receive(snap([row("k1", waiting: true, ask: perm), row("t1")], at: 3), at: t0)
        p.toggle()
        XCTAssertFalse(p.isOpen)
        p.receive(snap([row("k1", waiting: true, ask: perm), row("t1")], at: 4), at: t0)
        XCTAssertFalse(p.isOpen, "closed with the request still open: it stays closed, the capsule stays amber")
        XCTAssertEqual(p.look, .waiting)
    }

    func testAResultShowsForAFewSecondsWithItsToneThenTheCapsuleKeepsItsColourForTheMinute() {
        var p = LivePresenter()
        p.receive(snap([row("t1")], at: 0), at: t0)
        XCTAssertEqual(p.receive(snap([], ended: [end("t1", at: 9)], at: 10), at: t0), .done)
        XCTAssertEqual(p.opener, .result)
        XCTAssertEqual(p.shownEnd?.id, "t1")
        XCTAssertEqual(p.look, .done)
        p.tick(t0.addingTimeInterval(LivePresenter.resultShown))
        XCTAssertFalse(p.isOpen)
        XCTAssertEqual(p.look, .done, "nothing runs: the last end colours the capsule for the rest of the minute")
        p.receive(snap([], at: 80), at: t0.addingTimeInterval(70))
        XCTAssertFalse(p.visible)
    }

    // 2026-09-30, user: 遇到报错、任务完成之类的也要提示；不然报错静默消失都不知道.
    func testAFailureStaysUntilItIsLookedAt() {
        var p = LivePresenter()
        p.receive(snap([row("t1"), row("t2")], at: 0), at: t0)
        XCTAssertEqual(p.receive(snap([row("t2")], ended: [end("t1", ok: false, at: 9)], at: 10), at: t0), .failed)
        XCTAssertEqual(p.trail, .result(ok: false))
        p.tick(t0.addingTimeInterval(LivePresenter.resultShown))
        XCTAssertFalse(p.isOpen)
        XCTAssertEqual(p.look, .incomplete, "still red while t2 runs")
        p.close()   // a click in another app closed nothing it had not opened
        p.receive(snap([], at: 200), at: t0.addingTimeInterval(200))
        XCTAssertTrue(p.visible, "past the minute's window: still there")
        XCTAssertEqual(p.cardEnds.map(\.id), ["t1"])
        p.toggle()
        XCTAssertEqual(p.opener, .user)
        p.toggle()
        XCTAssertFalse(p.visible, "looked at: gone")
    }

    func testFailuresListTheNewestFirstAndARequestComesFirst() {
        var p = LivePresenter()
        p.receive(snap([row("t1"), row("t2"), row("t3")], at: 0), at: t0)
        p.receive(snap([row("t3")], ended: [end("t2", ok: false, at: 9), end("t1", ok: false, at: 8)], at: 10), at: t0)
        p.tick(t0.addingTimeInterval(20))
        XCTAssertEqual(p.cardEnds.map(\.id), ["t2", "t1"])
        p.receive(snap([row("k1", waiting: true, ask: perm), row("t3")], ended: [end("t2", ok: false, at: 9), end("t1", ok: false, at: 8)], at: 30), at: t0)
        XCTAssertNil(p.shownEnd, "a request is never covered")
        XCTAssertEqual(p.look, .waiting)
        p.opened(LiveSnapshot.End(id: "t2", title: "", line: "", ok: false, at: t0))
        XCTAssertEqual(p.unseenFailures.map(\.id), ["t1"])
    }

    func testTheTerminalOnScreenSaysNothingOfItsOwnTurns() {
        var p = LivePresenter()
        p.receive(snap([row("k1")], at: 0), at: t0)
        let failed = LiveSnapshot.End(id: "k1", title: "fix", line: "rate_limit", ok: false, at: t0.addingTimeInterval(9))
        XCTAssertNil(p.receive(snap([], ended: [failed], at: 10), at: t0, watching: ["k1", "k7"]), "one of the panes on screen")
        XCTAssertFalse(p.isOpen)
        XCTAssertTrue(p.unseenFailures.isEmpty)
        let again = LiveSnapshot.End(id: "k1", title: "fix", line: "rate_limit", ok: false, at: t0.addingTimeInterval(19))
        XCTAssertEqual(p.receive(snap([], ended: [again, failed], at: 20), at: t0, watching: []), .failed, "another turn, not looked at")
        p.receive(snap([], ended: [again, failed], at: 21), at: t0, watching: ["k1"])
        XCTAssertTrue(p.unseenFailures.isEmpty, "opened in the window: seen")
    }

    /// docs/mesh-v0.md §5.2 跨节点的提醒 (2026-10-11, user: 我用其他mac的时候没有实时通知): this Mac's service lists what
    /// waits on the nodes it uses and what ended there, each with its node. Two nodes may both have a terminal `t5`.
    func testAnotherNodesRowsAndResultsAreToldApartByTheirNode() throws {
        let json = """
        {"rows":[
          {"id":"t5","kind":"terminal","title":"这台的终端","step":"","startedAt":1790000000000,"needsYou":true,"ask":{"kind":"permission","id":"a1","tool":"Bash","target":"ls","where":"~"}},
          {"id":"t5","kind":"terminal","title":"那台的终端","step":"","startedAt":1790000000000,"needsYou":true,"ask":{"kind":"permission","id":"a1","tool":"Bash","target":"ls","where":"~"},
           "node":{"id":"7c1e5a90b3d2","name":"Studio"}}],
         "running":0,"waiting":2,
         "ended":[{"kind":"terminal","id":"k1","title":"那台的终端","line":"好了","ok":true,"at":1790000001000,"node":{"id":"7c1e5a90b3d2","name":"Studio"}}],
         "open":0,"now":1790000002000}
        """
        let live = try JSONDecoder().decode(LiveSnapshot.self, from: Data(json.utf8))
        XCTAssertNil(live.rows[0].node)
        XCTAssertEqual(live.rows[1].node, LiveSnapshot.Node(id: "7c1e5a90b3d2", name: "Studio"))
        XCTAssertEqual(live.rows.map(\.key), ["t5", "7c1e5a90b3d2/t5"], "the same id on two nodes is two rows")
        XCTAssertEqual(live.ended[0].itemKey, "7c1e5a90b3d2/k1")
        XCTAssertNotEqual(LivePresenter.askKey(live.rows[0]), LivePresenter.askKey(live.rows[1]), "and two requests")

        // The other node's request sounds, though this Mac's of the same id was known already.
        var p = LivePresenter()
        let own = live.rows[0], theirs = live.rows[1]
        p.receive(snap([own], at: 0), at: t0)
        XCTAssertEqual(p.receive(snap([own, theirs], at: 1), at: t0.addingTimeInterval(1)), .needsYou)

        // A terminal `k1` on screen in a window on this Mac is not that node's `k1`: its result is told. With the
        // window on that node and the terminal on screen, it is not.
        let theirEnd = LiveSnapshot.End(id: "k1", title: "k1", line: "好了", ok: true, at: t0.addingTimeInterval(9), node: theirs.node)
        var here = LivePresenter()
        here.receive(snap([], at: 8), at: t0.addingTimeInterval(8))
        XCTAssertEqual(here.receive(snap([], ended: [theirEnd], at: 10), at: t0.addingTimeInterval(10), watching: ["k1"]), .done)
        var there = LivePresenter()
        there.receive(snap([], at: 8), at: t0.addingTimeInterval(8))
        XCTAssertNil(there.receive(snap([], ended: [theirEnd], at: 10), at: t0.addingTimeInterval(10), watching: [LiveSnapshot.key("k1", on: "7c1e5a90b3d2")]))
    }

    func testAResultNeverCoversARequest() {
        var p = LivePresenter()
        p.receive(snap([row("t1"), row("t2")], at: 0), at: t0)
        p.receive(snap([row("k1", waiting: true, ask: perm), row("t2")], ended: [end("t1", at: 4)], at: 5), at: t0)
        XCTAssertEqual(p.opener, .request)
        XCTAssertNil(p.shownEnd)
        XCTAssertEqual(p.look, .waiting)
    }

    func testAnEndWhileOthersRunShowsThenTheCapsuleGoesBackToWork() {
        var p = LivePresenter()
        p.receive(snap([row("t1"), row("t2")], at: 0), at: t0)
        p.receive(snap([row("t2")], ended: [end("t1", at: 4)], at: 5), at: t0)
        XCTAssertEqual(p.look, .done)
        p.tick(t0.addingTimeInterval(5))
        XCTAssertEqual(p.look, .busy)
        XCTAssertEqual(p.trail, .word("Busy", waiting: false))
    }

    func testAnOldEndSeenLateDoesNotOpenTheCard() {
        var p = LivePresenter()
        p.receive(snap([], at: 0), at: t0)
        p.receive(snap([], ended: [end("t1", at: 0)], at: 30), at: t0)
        XCTAssertFalse(p.isOpen)
        XCTAssertEqual(p.look, .done)
    }

    func testTheServiceGoneHidesEverything() {
        var p = LivePresenter()
        p.receive(snap([row("t1")], at: 0), at: t0)
        p.toggle()
        p.receive(nil, at: t0)
        XCTAssertFalse(p.visible)
        XCTAssertFalse(p.isOpen)
    }

    func testTheCardShowsThreeRowsAndCountsTheRest() {
        var p = LivePresenter()
        p.receive(snap((1...5).map { row("t\($0)") }, at: 0), at: t0)
        XCTAssertEqual(p.cardRows.map(\.id), ["t1", "t2", "t3"])
        XCTAssertEqual(p.moreRows, 2)
    }

    /// ui-v0 §7.4 (2026-10-03): the card steps fast only while something on it spins; requests alone only turn their
    /// clocks; results are still.
    func testTheCardMovesOnlyForWhatItShows() {
        var p = LivePresenter()
        p.receive(snap([row("t1", at: -3)], at: 0), at: t0)
        XCTAssertTrue(p.cardSpins, "a task at work: its spinner and the mark's block")
        XCTAssertEqual(p.cardClocks, [t0.addingTimeInterval(-3)])

        p.receive(snap([row("k1", waiting: true, ask: perm, at: -8)], at: 1), at: t0)
        XCTAssertFalse(p.cardSpins, "a request alone: a square, the mark's end amber")
        XCTAssertEqual(p.cardClocks, [t0.addingTimeInterval(-8)])

        p.receive(snap([row("k1", waiting: true, ask: perm, at: -8), row("t1", at: -3)], at: 2), at: t0)
        XCTAssertTrue(p.cardSpins, "a request and a task at work: the task's row and the tally spin")

        p.receive(snap([], ended: [end("t1", at: 3)], at: 3), at: t0.addingTimeInterval(3))
        XCTAssertNotNil(p.shownEnd)
        XCTAssertFalse(p.cardSpins, "a result: nothing moves")
        XCTAssertEqual(p.cardClocks, [])
    }

    func testEndingTheHeldTerminalsAsksTheServiceAndWaitsForItsAnswer() async throws {
        let stub = StubTransport { _ in (200, #"{"ended":2}"#) }
        let client = DaemonClient(port: 4811, transport: stub)
        let ended = try await client.endHeldTerminals()
        XCTAssertEqual(ended, 2)
        XCTAssertEqual(stub.requests.map { "\($0.httpMethod ?? "") \($0.url?.path() ?? "")" }, ["POST /terminals/held/end"])
        XCTAssertGreaterThanOrEqual(stub.requests.first?.timeoutInterval ?? 0, 15, "each program has the kill grace and more")
    }

    func testTheHeldTerminalsAreCountedByTheServiceOnceTakenUp() async throws {
        let stub = StubTransport { _ in (200, #"{"running":3}"#) }
        let running = try await DaemonClient(port: 4811, transport: stub).heldTerminalsRunning()
        XCTAssertEqual(running, 3)
        XCTAssertEqual(stub.requests.map { "\($0.httpMethod ?? "") \($0.url?.path() ?? "")" }, ["GET /terminals/held"])
        XCTAssertGreaterThanOrEqual(stub.requests.first?.timeoutInterval ?? 0, 30, "it answers once the taking up is done")
    }

    func testAnswersGoToTheRightRoutes() async throws {
        let stub = StubTransport { _ in (200, #"{"ok":true}"#) }
        let client = DaemonClient(port: 4811, transport: stub)
        try await client.decide(row("k 1", waiting: true, ask: perm), allow: true)
        try await client.decide(row("k2", waiting: true, ask: .decide(id: "p2", tool: "Bash", target: "rm", place: "~")), allow: false)
        try await client.decide(row("k3", waiting: true), allow: true)
        let sent = stub.requests.map { "\($0.httpMethod ?? "") \($0.url?.path(percentEncoded: true) ?? "") \(String(decoding: $0.httpBody ?? Data(), as: UTF8.self))" }
        XCTAssertEqual(sent, [#"POST /terminals/k%201/permissions/p1 {"decision":"allow"}"#, #"POST /terminals/k2/permissions/p2 {"decision":"deny"}"#],
                       "a row with nothing to allow sends nothing")
    }

    /// A question the agent asks is put to you as a question, answered in its terminal: never as Allow or Deny (user
    /// #3917: the Mac's card showed an empty 同意/拒绝 for it). So is any ask not plainly a permission (review #3922): a
    /// permission with the question's tool (a service that could not read the question), one with no tool, a kind
    /// not known. A service from before kinds, with a tool, is still a permission.
    func testAQuestionIsNeverAllowOrDeny() async throws {
        func ask(_ json: String) throws -> LiveSnapshot.Ask? {
            let row = #"{"rows":[{"id":"k1","kind":"terminal","title":"t","step":"等你处理","startedAt":0,"needsYou":true,"ask":"# + json + #"}],"ended":[]}"#
            return try JSONDecoder().decode(LiveSnapshot.self, from: Data(row.utf8)).rows.first?.ask
        }
        XCTAssertEqual(try ask(#"{"kind":"question","id":"q1","questionId":"","text":"用哪个数据库？","options":["Postgres","SQLite"],"answerable":false}"#),
                       .question(id: "q1", text: "用哪个数据库？", options: ["Postgres", "SQLite"]))
        XCTAssertEqual(try ask(#"{"kind":"permission","id":"q2","tool":"AskUserQuestion","target":"","where":"~/w"}"#), .question(id: "q2", text: "", options: []))
        XCTAssertEqual(try ask(#"{"kind":"permission","id":"q3","tool":"","target":"","where":"~/w"}"#), .question(id: "q3", text: "", options: []))
        XCTAssertEqual(try ask(#"{"kind":"form","id":"q4","tool":"Bash","target":"ls"}"#), .question(id: "q4", text: "", options: []))
        XCTAssertEqual(try ask(#"{"id":"p5","tool":"Bash","target":"ls","where":"~"}"#), .decide(id: "p5", tool: "Bash", target: "ls", place: "~"))
        XCTAssertEqual(try ask(#"{"kind":"permission","id":"p6","tool":"Bash","target":"npm test","where":"~/w"}"#), .decide(id: "p6", tool: "Bash", target: "npm test", place: "~/w"))
        // Only an ask with no kind at all is an old service's; blanks around a tool are not a tool (review #3934).
        XCTAssertEqual(try ask(#"{"kind":null,"id":"q7","tool":"Bash"}"#), .question(id: "q7", text: "", options: []))
        XCTAssertEqual(try ask(#"{"kind":42,"id":"q8","tool":"Bash"}"#), .question(id: "q8", text: "", options: []))
        XCTAssertEqual(try ask(#"{"kind":"permission","id":"q9","tool":" "}"#), .question(id: "q9", text: "", options: []))
        XCTAssertEqual(try ask(#"{"kind":"permission","id":"q10","tool":" AskUserQuestion "}"#), .question(id: "q10", text: "", options: []))
        XCTAssertEqual(LiveSnapshot.Ask.questionLine("", step: ""), "它在问你问题")
        XCTAssertEqual(LiveSnapshot.Ask.questionLine("", step: "等你处理"), "等你处理")
        XCTAssertEqual(LiveSnapshot.Ask.questionLine("用哪个？", step: "等你处理"), "用哪个？")

        // Nor is it ever sent as an answer to a permission.
        let stub = StubTransport { _ in (200, #"{"ok":true}"#) }
        let client = DaemonClient(port: 4811, transport: stub)
        try await client.decide(row("k1", waiting: true, ask: .question(id: "q1", text: "用哪个数据库？", options: ["Postgres"])), allow: true)
        XCTAssertEqual(stub.requests.count, 0)
    }
}
