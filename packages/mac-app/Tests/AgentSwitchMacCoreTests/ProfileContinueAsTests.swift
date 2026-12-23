import XCTest
@testable import AgentSwitchMacCore

/// `Continue As` for a whole profile (`POST /terminals/continue-as`): listed first, then moved once confirmed.
final class ProfileContinueAsTests: XCTestCase {
    private func body(_ request: URLRequest) -> [String: Any] {
        (request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]) ?? [:]
    }

    func testThePlanAsksWithoutConfirmingAndReadsWhatMovesAndWhatStays() async throws {
        let stub = StubTransport { _ in
            (200, #"{"moves":[{"id":"t1","name":"api"}],"skipped":[{"id":"t2","name":"web","reason":"正在干活"}],"confirm":"这些终端会结束当前进程"}"#)
        }
        let plan = try await DaemonClient(port: 1, transport: stub).continueAsPlan(harness: "claude-code", from: "default", to: "a1b2c3")
        XCTAssertEqual(plan, ContinueAsPlan(moves: [.init("t1", "api")], skipped: [.init("t2", "web", "正在干活")], confirm: "这些终端会结束当前进程"))
        let request = try XCTUnwrap(stub.requests.first)
        XCTAssertEqual("\(request.httpMethod!) \(request.url!.path)", "POST /terminals/continue-as")
        // Strict on the service's side: nothing it does not take, and no `confirmed` till the user has.
        XCTAssertEqual(Set(body(request).keys), ["harness", "from", "to"])
        XCTAssertEqual(body(request)["to"] as? String, "a1b2c3")
    }

    func testConfirmedSendsTheListedIdsAndWaitsLongEnoughForEach() async throws {
        let stub = StubTransport { _ in
            (200, #"{"results":[{"id":"t1","name":"api","ok":true,"terminal":"t9"},{"id":"t3","name":"docs","ok":false,"error":"在等你回答"}]}"#)
        }
        let results = try await DaemonClient(port: 1, transport: stub).continueAs(harness: "codex", from: "a1b2c3", to: "default", ids: ["t1", "t3"])
        XCTAssertEqual(results, [ContinueAsResult(id: "t1", name: "api", ok: true, terminal: "t9"),
                                 ContinueAsResult(id: "t3", name: "docs", ok: false, error: "在等你回答")])
        let request = try XCTUnwrap(stub.requests.first)
        XCTAssertEqual(body(request)["confirmed"] as? Bool, true)
        XCTAssertEqual(body(request)["ids"] as? [String], ["t1", "t3"])
        // Two terminals, each up to 15 s to be ready besides stopping the old: far past the session's 5 s.
        XCTAssertEqual(request.timeoutInterval, 90)
        XCTAssertGreaterThanOrEqual(ContinueAsWords.timeout(count: 10), 10 * 15 + 30)
    }

    func testABatchAlreadyRunningIsSaidInTheServicesWords() async {
        let stub = StubTransport { _ in (409, #"{"error":"上一批还在切换，请稍后重试。"}"#) }
        do { _ = try await DaemonClient(port: 1, transport: stub).continueAs(harness: "codex", from: "a", to: "default", ids: ["t1"]); XCTFail() } catch {
            XCTAssertEqual((error as? DaemonError)?.reason, "上一批还在切换，请稍后重试。")
        }
    }

    func testSummary() {
        let ok = ContinueAsResult(id: "a", name: "a", ok: true, terminal: "b"), no = ContinueAsResult(id: "c", name: "c", ok: false, error: "x")
        XCTAssertEqual(ContinueAsWords.summary([ok]), "1 moved")
        XCTAssertEqual(ContinueAsWords.summary([ok, ok]), "2 moved")
        // One closed while the batch ran is said as not moved, nothing about an old terminal kept (review #3731).
        XCTAssertEqual(ContinueAsWords.summary([no]), "1 not moved")
        XCTAssertEqual(ContinueAsWords.summary([ok, no]), "1 moved, 1 not moved")
    }

    func testPanesShowingAMovedTerminalShowTheNewOne() throws {
        // Three panes: t1 moved, t2 failed (not in `moved`), and an empty one.
        var root = TerminalPanes.single("t1")
        root = try XCTUnwrap(TerminalPanes.split(root, 1, .right, "t2")).root
        root = try XCTUnwrap(TerminalPanes.split(root, 1, .bottom)).root
        let next = TerminalPanes.replacing(root, ["t1": "n1", "t9": "n9"])
        XCTAssertEqual(TerminalPanes.panes(of: next).map(\.term), ["n1", nil, "t2"])
        XCTAssertEqual(TerminalPanes.panes(of: next).map(\.id), TerminalPanes.panes(of: root).map(\.id))
        XCTAssertEqual(TerminalPanes.replacing(root, [:]), root)
    }

    func testPanesOfTerminalsBeingMovedStayTillTheBatchIsDone() throws {
        // Two panes: t1 is being moved and has left the list already (its old terminal removed), t2 is still there.
        let root = try XCTUnwrap(TerminalPanes.split(TerminalPanes.single("t1"), 1, .right, "t2")).root
        let json = #"[{"id":"t2","harness":"codex","name":"web","cwd":"/tmp","status":"idle","pid":1,"createdAt":1,"cols":80,"rows":24}]"#
        let listed = try JSONDecoder().decode([TerminalInfo].self, from: Data(json.utf8))
        // As before: a pane whose terminal is gone closes (review #3731: the batch's result would come too late).
        XCTAssertEqual(TerminalPanes.panes(of: TerminalPanes.settle(root, listed, closing: true)).map(\.term), ["t2"])
        // Held while it moves, then shown as the new one in its own pane.
        let held = TerminalPanes.settle(root, listed, closing: true, keeping: ["t1"])
        XCTAssertEqual(held, root)
        XCTAssertEqual(TerminalPanes.panes(of: TerminalPanes.replacing(held, ["t1": "n1"])).map(\.term), ["n1", "t2"])
    }

    private func listed(_ ids: String...) -> [TerminalInfo] {
        ids.map { TerminalInfo(id: $0, harness: "claude-code", cwd: "/tmp", name: $0, status: "idle", agentSessionId: "s-" + $0) }
    }

    func testANewTerminalIsHeldTillAListHasItOrItIsLate() throws {
        let start = Date(timeIntervalSince1970: 1_000)
        let root = try XCTUnwrap(TerminalPanes.split(TerminalPanes.single("old"), 1, .right, "other")).root
        var hold = PaneHold()
        hold.hold(["old"])
        // While the batch runs the old one leaves the list: its pane stays.
        var layout = TerminalPanes.settle(root, listed("other"), closing: true, keeping: hold.keeping(listed: ["other"], now: start))
        XCTAssertEqual(TerminalPanes.panes(of: layout).map(\.term), ["old", "other"])
        hold.done(["old": "new"], of: ["old"], now: start)
        layout = TerminalPanes.replacing(layout, ["old": "new"])
        // A list asked for before the new one was made comes after (review #3738): the new one's pane stays.
        let late = TerminalPanes.settle(layout, listed("other"), closing: true, keeping: hold.keeping(listed: ["other"], now: start + 1))
        XCTAssertEqual(TerminalPanes.panes(of: late).map(\.term), ["new", "other"])
        // Once a list has it, it is the list's again; and one never listed is let go after a while.
        XCTAssertEqual(hold.keeping(listed: ["new", "other"], now: start + 2), [])
        var never = PaneHold()
        never.done(["a": "b"], of: ["a"], now: start)
        XCTAssertEqual(never.keeping(listed: [], now: start + 1), ["b"])
        XCTAssertEqual(never.keeping(listed: [], now: start + PaneHold.arriving + 1), [])
    }

    func testANewTerminalOpenedMeanwhileStaysWhereTheUserPutIt() throws {
        // The user opened the new one in the right pane while waiting: the left (old) pane closes, no terminal twice.
        let root = try XCTUnwrap(TerminalPanes.split(TerminalPanes.single("old"), 1, .right, "new")).root
        let after = TerminalPanes.replacing(root, ["old": "new"])
        XCTAssertTrue(TerminalPanes.valid(after))
        XCTAssertEqual(TerminalPanes.panes(of: after).map(\.id), [2])
        XCTAssertEqual(TerminalPanes.panes(of: after).map(\.term), ["new"])
    }

    func testAHeldPaneIsSaidHeldWhileMovingAndTillItsNewOneIsListed() {
        let start = Date(timeIntervalSince1970: 1_000)
        var hold = PaneHold()
        XCTAssertFalse(hold.holds("old"))
        hold.hold(["old"])
        // The page asks this before it shows another terminal in a pane whose terminal went (review #3741).
        XCTAssertTrue(hold.holds("old"))
        hold.done(["old": "new"], of: ["old"], now: start)
        XCTAssertFalse(hold.holds("old"))
        XCTAssertTrue(hold.holds("new"))
        _ = hold.keeping(listed: ["new"], now: start + 1)
        XCTAssertFalse(hold.holds("new"))
        XCTAssertFalse(hold.holds(nil))
    }

    func testAListAskedBeforeTheBatchEndedIsNotTakenAfterOneThatHasTheNewTerminal() {
        // Review #3746/#3749: a GET is out when the batch ends; a newer GET with the new terminal is answered first,
        // then the old one (no new terminal) comes. The panes are to follow the newer one only.
        var turns = ListTurns()
        let old = turns.ask()
        turns.outdate()
        let fresh = turns.ask()
        XCTAssertTrue(turns.answered(fresh))
        XCTAssertFalse(turns.answered(old))
        // Without a batch too: an answer older than the one taken is not taken.
        let a = turns.ask(), b = turns.ask()
        XCTAssertTrue(turns.answered(b))
        XCTAssertFalse(turns.answered(a))
        // In order, each is taken.
        let c = turns.ask()
        XCTAssertTrue(turns.answered(c))
        // Asked before the batch ended, answered with nothing newer taken: still stale.
        let d = turns.ask()
        turns.outdate()
        XCTAssertFalse(turns.answered(d))
    }
}
