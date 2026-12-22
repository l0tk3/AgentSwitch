import XCTest
@testable import AgentSwitchMacCore

/// Restart on New Version (`POST /terminals/restart`, lead #4085): listed first, then just those listed; the panes
/// follow each session to its new terminal.
final class TerminalRestartTests: XCTestCase {
    private func body(_ request: URLRequest) -> [String: Any] {
        (request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]) ?? [:]
    }

    private func terminal(_ id: String, session: String? = nil, status: String = "idle", harness: String = "claude-code") -> TerminalInfo {
        TerminalInfo(id: id, harness: harness, cwd: "/tmp", name: id, status: status, agentSessionId: session)
    }

    func testTheMarksAreReadAndKeptWhenTheStreamChangesTheTerminal() throws {
        let json = #"[{"id":"a","harness":"codex","status":"idle","outdated":true,"restartPending":true},{"id":"b","harness":"codex","status":"idle"}]"#
        let list = try JSONDecoder().decode([TerminalInfo].self, from: Data(json.utf8))
        XCTAssertEqual(list.map(\.outdated), [true, false])
        XCTAssertEqual(list.map(\.restartPending), [true, false])
        let working = list[0].with(status: "working")
        XCTAssertTrue(working.outdated && working.restartPending)
    }

    func testOnlyRunningOldOnesNotAlreadyWaitingAreCounted() {
        let list = [terminal("new"), terminal("old").onOldVersion(), terminal("waits").onOldVersion(pending: true), terminal("ended", status: "exited").onOldVersion()]
        XCTAssertEqual(list.toRestart.map(\.id), ["old"])
        XCTAssertEqual(list.map { RestartWords.mark($0, restarting: false) }, [nil, "Old Version", "Restarts when idle", nil])
        XCTAssertEqual(RestartWords.mark(list[1], restarting: true), "Restarting")
    }

    func testThePlanAsksAboutTheCountedOnesAndKeepsNoOther() async throws {
        // The service lists one more (`t9`, queued meanwhile): it is neither shown nor confirmed (review #4112).
        let stub = StubTransport { _ in
            (200, #"{"restarts":[{"id":"t1","name":"api","outdated":true},{"id":"t9","name":"other","outdated":true}],"waits":[{"id":"t2","name":"web","code":"working","reason":"Working"}],"skipped":[{"id":"t3","name":"new","code":"no-session","reason":"No session yet"}],"confirm":"Each one is ended"}"#)
        }
        let plan = try await DaemonClient(port: 1, transport: stub).restartPlan(["t1", "t2", "t3"])
        let request = try XCTUnwrap(stub.requests.first)
        XCTAssertEqual("\(request.httpMethod!) \(request.url!.path)", "POST /terminals/restart")
        // The service is strict, and nothing is confirmed till the user has.
        XCTAssertEqual(Set(body(request).keys), ["ids"])
        XCTAssertEqual(plan.ids, ["t1", "t2"])
        XCTAssertEqual(RestartWords.question(plan), "Restarts now: api\nRestarts when idle: web (Working)\nLeft as is: new (No session yet)\nEach one is ended.")
    }

    func testConfirmedSendsTheIdsToTheNodeAskedAndReadsEachOutcome() async throws {
        let stub = StubTransport { _ in
            (200, #"{"results":[{"id":"t1","name":"api","ok":true,"terminal":"n1"},{"id":"t2","name":"web","ok":false,"pending":true,"code":"working","error":"Restarted once it rests"},{"id":"t3","name":"docs","ok":false,"code":"failed","error":"Folder gone"}]}"#)
        }
        let node = DaemonClient(port: 1, transport: stub).onNode("n-a")
        let results = try await node.restartTerminals(["t1", "t2", "t3"])
        let request = try XCTUnwrap(stub.requests.first)
        XCTAssertEqual(request.url!.path, "/nodes/n-a/terminals/restart")
        XCTAssertEqual(body(request)["ids"] as? [String], ["t1", "t2", "t3"])
        XCTAssertEqual(body(request)["confirmed"] as? Bool, true)
        XCTAssertEqual(request.timeoutInterval, 120)
        XCTAssertEqual(results.map(\.terminal), ["n1", nil, nil])
        // One that waits did not fail.
        XCTAssertEqual(RestartWords.failed(results), "docs: Folder gone")
        XCTAssertNil(RestartWords.failed(Array(results.prefix(2))))
    }

    func testCancelNamesTheTerminalAndARefusalIsInTheServicesWords() async throws {
        let stub = StubTransport { _ in (409, #"{"error":"Already restarting"}"#) }
        do { try await DaemonClient(port: 1, transport: stub).cancelRestart("t1"); XCTFail("refused") } catch {
            XCTAssertEqual(RestartWords.refused(error, confirmed: false), "Already restarting")
        }
        XCTAssertEqual(stub.requests.first?.url?.path, "/terminals/t1/restart/cancel")
        // Asked for without an answer: not said to have failed.
        XCTAssertTrue(RestartWords.refused(DaemonError.unreachable("x"), confirmed: true).contains("may still be under way"))
    }

    // MARK: the panes follow

    private func shown(_ root: PaneNode, _ list: [TerminalInfo]) -> [String?] {
        TerminalPanes.panes(of: TerminalPanes.settle(TerminalPanes.replacing(root, TerminalPanes.following(root, list)), list, closing: true)).map(\.term)
    }

    func testAPaneFollowsItsSessionWhenTheMarkWentBeforeTheTerminal() throws {
        var root = try XCTUnwrap(TerminalPanes.split(TerminalPanes.single("old"), 1, .right, "other")).root
        let other = terminal("other", session: "s2")
        root = TerminalPanes.settle(root, [terminal("old", session: "s1").onOldVersion(pending: true), other], closing: true)
        // The service takes the mark off first (review #4435): a list then has the old one, unmarked.
        let unmarked = [terminal("old", session: "s1").onOldVersion(), other]
        XCTAssertEqual(shown(root, unmarked), ["old", "other"])
        root = TerminalPanes.settle(root, unmarked, closing: true)
        // Then the new one in its place, in the same pane, with the other pane as it was.
        let after = [other, terminal("new", session: "s1")]
        XCTAssertEqual(shown(root, after), ["new", "other"])
        // As before this change: the pane was closed.
        XCTAssertEqual(TerminalPanes.panes(of: TerminalPanes.settle(root, after, closing: true)).map(\.term), ["other"])
    }

    func testAPaneJustPickedFollowsBeforeAnotherList() {
        // Picked, then restarted before the next poll (review #4457): the pane has its session from the list at hand.
        let list = [terminal("other", session: "s2"), terminal("old", session: "s1").onOldVersion()]
        let picked = TerminalPanes.show(TerminalPanes.settle(TerminalPanes.single("other"), list), 1, "old")
        let after = [list[0], terminal("new", session: "s1")]
        XCTAssertEqual(TerminalPanes.following(picked, after), [:])
        XCTAssertEqual(TerminalPanes.following(TerminalPanes.remembering(picked, list), after), ["old": "new"])
        // One the list does not have yet is kept, not emptied.
        XCTAssertEqual(TerminalPanes.remembering(TerminalPanes.single("made"), list), TerminalPanes.single("made"))
    }

    func testAPageMadeAnewFollowsFromWhatItKept() throws {
        // On another node and back while it restarted: the page is new, and knows only the panes it kept.
        let root = TerminalPanes.settle(TerminalPanes.single("old"), [terminal("old", session: "s1")])
        let kept = try XCTUnwrap(TerminalPanes.restore(TerminalPanes.kept(root)))
        XCTAssertEqual(TerminalPanes.following(kept, [terminal("new", session: "s1")]), ["old": "new"])
    }

    func testNothingElseIsFollowed() {
        let root = TerminalPanes.settle(TerminalPanes.single("old"), [terminal("old", session: "s1")])
        // Still there; another session; another agent's; ended; a fork of it; held by a batch Continue As.
        XCTAssertEqual(TerminalPanes.following(root, [terminal("old", session: "s1"), terminal("new", session: "s1")]), [:])
        XCTAssertEqual(TerminalPanes.following(root, [terminal("new", session: "s2")]), [:])
        XCTAssertEqual(TerminalPanes.following(root, [terminal("new", session: "s1", harness: "codex")]), [:])
        XCTAssertEqual(TerminalPanes.following(root, [terminal("new", session: "s1", status: "exited")]), [:])
        let fork = TerminalInfo(id: "f", harness: "claude-code", cwd: "/tmp", name: "f", status: "idle", resumedFrom: "s1", forked: true)
        XCTAssertEqual(TerminalPanes.following(root, [fork]), [:])
        XCTAssertEqual(TerminalPanes.following(root, [terminal("new", session: "s1")], keeping: ["old"]), [:])
    }

    func testAnOldOneHasALineUnderItBeforeItsSubagents() {
        let agent = TerminalInfo(id: "t", harness: "claude-code", cwd: "/tmp", name: "t", status: "idle").onOldVersion()
        let rows = TerminalListRows.build(TerminalTree.build(terminals: [agent, terminal("u")], sessions: [], git: [:]))
        XCTAssertEqual(rows.filter { if case .version = $0 { true } else { false } }.map(\.id), ["v:t"])
        XCTAssertTrue(TerminalListRows.subagents(of: agent.with(status: "exited"), under: "└─", depth: 0).isEmpty)
    }
}
