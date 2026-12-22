import XCTest
@testable import AgentSwitchKit

/// Review #1037 §5: Mac A slow, Mac B chosen and fast, A's answer last — only B's is kept, success or failure.
@MainActor
final class MacTurnTests: XCTestCase {
    private let lan = APIEndpoint(host: "192.168.1.5", port: 4713, kind: .lan)

    func testALateAnswerFromTheMacBeforeIsDropped() async {
        let turn = MacTurn()
        var list: [String] = []
        var error: String?
        var answerA: CheckedContinuation<Result<String, Error>, Never>?

        func act(_ answer: @escaping () async -> Result<String, Error>) async {
            let ticket = turn.ticket
            let got = await answer()
            guard turn.isNow(ticket) else { return }
            switch got {
            case .success(let v): list.append(v)
            case .failure(let e): error = "\(e)"
            }
        }

        let a = Task { await act { await withCheckedContinuation { answerA = $0 } } }
        while answerA == nil { await Task.yield() }
        turn.next()                                       // Mac B chosen
        await act { .success("B") }                       // B answers at once
        answerA?.resume(returning: .success("A"))         // A's comes last
        await a.value
        XCTAssertEqual(list, ["B"])

        answerA = nil
        let failing = Task { await act { await withCheckedContinuation { answerA = $0 } } }
        while answerA == nil { await Task.yield() }
        turn.next()
        answerA?.resume(returning: .failure(URLError(.timedOut)))
        await failing.value
        XCTAssertNil(error, "nor its failure")
        XCTAssertFalse(turn.isNow(0))
        XCTAssertTrue(turn.isNow(turn.ticket))
    }

    /// Lead #4390, #4402: A asked, B chosen, A's 401 (or any other failure) last — nothing is said of B; A come back to
    /// does not take it either. B's own 401 still counts.
    func testAnEarlierMacsLateFailureSaysNothingOfTheOneNow() async {
        let turn = MacTurn()
        let a = MacCall(AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: FakeTransport { req, _ in
            (json(["error": "revoked"]), httpResponse(req.url, status: 401))
        }, token: "a"), turn: turn)
        var late: (any Error)?
        do { _ = try await a.api.passwords() } catch { late = error }
        XCTAssertEqual(late as? APIError, .unauthorized)
        XCTAssertEqual(a.failure(late!), .unpaired(APIError.unauthorized.localizedDescription), "while it is the one")
        turn.next()                                       // B chosen
        XCTAssertNil(a.failure(late!))
        XCTAssertNil(a.failure(APIError.http(status: 500, message: "x")))
        let b = MacCall(a.api, turn: turn)
        XCTAssertEqual(b.failure(late!), .unpaired(APIError.unauthorized.localizedDescription), "B's own")
        XCTAssertEqual(b.failure(APIError.http(status: 500, message: "x")), .said("x"))
        XCTAssertNil(b.failure(APIError.transport("down")), "the connection line's")
        XCTAssertNil(b.failure(CancellationError()))
        turn.next()                                       // A again: another turn
        XCTAssertNil(a.failure(late!))
    }

    /// A page opened on A, tapped after B was chosen: nothing goes to B, nor to A.
    func testAPagesTapAfterAnotherMacIsChosenSendsNothing() async {
        let turn = MacTurn(), sent = FakeTransport()
        let page = MacCall(AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: sent, token: "a"), turn: turn)
        turn.next()
        let answer = await page.ask { try await $0.deletePassword("p1") }
        XCTAssertNil(answer)
        XCTAssertTrue(sent.requests.isEmpty)
    }

    /// A room read in the order asked (review #1251, #1276): an answer to an earlier one — new, unchanged, gone or an
    /// error — after a later one was taken changes nothing; a later one after an earlier error still counts.
    func testReadingsAreTakenInTheOrderAsked() {
        var order = ReadOrder()
        let old = order.ask()
        let new = order.ask()
        XCTAssertTrue(order.take(new), "the later one answered first")
        XCTAssertFalse(order.take(old), "the earlier one, late: its 404 closes nothing, its error says nothing")
        let third = order.ask()
        let fourth = order.ask()
        XCTAssertTrue(order.take(third), "an error, taken in its turn")
        XCTAssertTrue(order.take(fourth))
        XCTAssertFalse(order.take(fourth), "not taken twice")
    }

    /// Lead #4187, review #4185: a session continued on Mac A, Mac B chosen meanwhile. A's late 409 or 422 asks nothing
    /// of B; a question already open sends nothing, to B or to A; A's late terminal is not handed on.
    func testAResumeBegunOnOneMacNeverReachesTheNext() async throws {
        let gate = Gate()
        let macA = FakeTransport { req, _ in await gate.wait(); return (Data(#"{"terminal":{"id":"a9","status":"idle"}}"#.utf8), httpResponse(req.url)) }
        let macB = FakeTransport()
        let turn = MacTurn()
        var api = AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: macA, token: "a")
        let op = ResumeOperation(call: MacCall(api, turn: turn),
                                 request: ResumeTerminalRequest(harness: "claude-code", cwd: "/p", agentSessionId: "s-a", profile: "work", allowContextTransfer: true))
        let pending = Task { await op.run() }
        while macA.requests.isEmpty { await Task.yield() }
        api = AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: macB, token: "b")   // Mac B chosen
        turn.next()
        await gate.open()
        let late = await pending.value
        XCTAssertNil(late, "A's terminal is not B's")
        for step in [op.forked(), op.inMode("bypass"), op.inFolder("/q"), op] {
            let got = await step.run()
            XCTAssertNil(got)
        }
        XCTAssertEqual(macA.requests.count, 1, "nothing more to A")
        XCTAssertEqual(macB.requests.count, 0, "and nothing of A's to B")
        let onB = await MacCall(api, turn: turn).ask { try await $0.restartPlan(["x"]) }
        XCTAssertNotNil(onB, "B's own is asked")
        XCTAssertEqual(macB.requests.count, 1)
    }

    /// The same with a restart: planned on A, confirmed after B was chosen; and A's late error is not shown on B.
    func testARestartPlannedOnOneMacIsNotConfirmedOnTheNext() async throws {
        let macA = FakeTransport { req, _ in (Data(#"{"restarts":[{"id":"t1","name":"a"}]}"#.utf8), httpResponse(req.url)) }
        let turn = MacTurn()
        let call = MacCall(AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: macA, token: "a"), turn: turn)
        let planned = await call.ask { try await $0.restartPlan(["t1"]) }
        let plan = try XCTUnwrap(planned).get()
        turn.next()
        let done = await call.ask { try await $0.restartTerminals(plan.ids) }
        XCTAssertNil(done)
        XCTAssertEqual(macA.requests.count, 1)

        let failing = MacCall(call.api, turn: turn)
        let late = await failing.ask { _ -> Int in await MainActor.run { turn.next() }; throw URLError(.timedOut) }
        XCTAssertNil(late)
    }

    /// Each answer changes its own part; the profile and the leave to take the old context along stay.
    func testTheAnswersInBetweenKeepTheProfile() {
        let op = ResumeOperation(call: MacCall(AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: FakeTransport(), token: "a"), turn: MacTurn()),
                                 request: ResumeTerminalRequest(harness: "claude-code", cwd: "/p", agentSessionId: "s", title: "t", mode: "bypass", profile: "work", allowContextTransfer: true))
        let end = op.inMode("auto").inFolder("/q").forked()
        XCTAssertEqual(end.request, ResumeTerminalRequest(harness: "claude-code", cwd: "/q", agentSessionId: "s", title: "t", mode: "auto", fork: true, profile: "work", allowContextTransfer: true))
        XCTAssertEqual(end.call, op.call)
    }

    private actor Gate {
        private var opened = false
        private var waiting: [CheckedContinuation<Void, Never>] = []
        func wait() async { if !opened { await withCheckedContinuation { waiting.append($0) } } }
        func open() { opened = true; waiting.forEach { $0.resume() }; waiting = [] }
    }
}
