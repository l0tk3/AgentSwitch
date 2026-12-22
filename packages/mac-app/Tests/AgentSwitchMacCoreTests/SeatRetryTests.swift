import XCTest
@testable import AgentSwitchMacCore

/// Retry of a failed turn (review #4301, lead #4311): the service is asked with what the screen showed, and never
/// typed into another way.
final class SeatRetryTests: XCTestCase {
    private func seat(_ handle: String, failed: String) throws -> RoomSeat {
        try JSONDecoder().decode(RoomSeat.self, from: Data(#"{"handle":"\#(handle)","terminal":"t-\#(handle)","state":"idle","failed":\#(failed)}"#.utf8))
    }

    private func sent(_ request: URLRequest) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
    }

    func testTheSessionAndTheFailureShownAreSent() async throws {
        let transport = DispatchFakeTransport { _, _ in (200, Data(#"{"ok":true}"#.utf8)) }
        let said = await SeatRetry.run([try seat("a", failed: #"{"at":1766394000123,"line":"x","session":"s1"}"#),
                                        try seat("b", failed: #"{"at":5,"line":"x","session":null}"#)], client: DaemonClient(port: 1, transport: transport))
        XCTAssertNil(said)
        XCTAssertEqual(transport.lines, ["POST /terminals/t-a/retry", "POST /terminals/t-b/retry"])
        let first = try sent(transport.requests[0]), second = try sent(transport.requests[1])
        XCTAssertEqual(first["session"] as? String, "s1")
        XCTAssertEqual(first["failedAt"] as? Int64, 1_766_394_000_123)
        XCTAssertTrue(second["session"] is NSNull, "said as null, not left out")
        XCTAssertEqual(second.count, 2)
    }

    func testOneRefusedIsSaidAndTheRestAreStillTried() async throws {
        let transport = DispatchFakeTransport { _, n in
            n == 0 ? (409, Data(#"{"error":"输入框里有字","code":"blocked"}"#.utf8)) : n == 1 ? (404, Data(#"{"error":"not found","code":"gone"}"#.utf8)) : (200, Data(#"{"ok":true}"#.utf8))
        }
        let failed = #"{"at":5,"line":"x","session":"s"}"#
        let said = await SeatRetry.run([try seat("a", failed: failed), try seat("b", failed: failed), try seat("c", failed: failed)], client: DaemonClient(port: 1, transport: transport))
        XCTAssertEqual(said, "没有重试 @a：输入框里有字；@b：" + SeatRetry.gone)
        XCTAssertEqual(transport.lines, ["POST /terminals/t-a/retry", "POST /terminals/t-b/retry", "POST /terminals/t-c/retry"])
    }

    /// An answer lost on the way: it may have gone, so neither is it called refused nor sent again.
    func testNoAnswerIsNotCalledRefused() async throws {
        let transport = DispatchFakeTransport { _, _ in throw URLError(.timedOut) }
        let said = await SeatRetry.run([try seat("a", failed: #"{"at":5,"line":"x","session":"s"}"#)], client: DaemonClient(port: 1, transport: transport))
        XCTAssertEqual(said, "没有收到确认，@a 可能已经重试，请先到终端里看一眼")
        XCTAssertEqual(transport.lines.count, 1)
    }

    /// Lost further on — a node's relay, an agent that did not confirm — is as little known (reviews #4325, #4328); it
    /// is said first, those refused for one reason together, and the next is still tried.
    func testA5xxMayHaveGone() async throws {
        let failed = #"{"at":5,"line":"x","session":"s"}"#
        let transport = DispatchFakeTransport { _, n in
            [(409, Data(#"{"error":"输入框里有字"}"#.utf8)), (502, Data(#"{"error":"A cannot be reached"}"#.utf8)), (409, Data(#"{"error":"输入框里有字"}"#.utf8)), (504, Data(#"{"error":"?"}"#.utf8))][n]
        }
        let said = await SeatRetry.run(try ["a", "b", "c", "d"].map { try seat($0, failed: failed) }, client: DaemonClient(port: 1, transport: transport).onNode("n"))
        XCTAssertEqual(said, "没有收到确认，@b @d 可能已经重试，请先到终端里看一眼。没有重试 @a @c：输入框里有字")
        XCTAssertEqual(transport.lines.count, 4)
    }

    /// While one is on its way: the same failure is not asked for again, another node's and the next failure are.
    @MainActor func testOnlyTheSameFailureWaits() async throws {
        let gate = Gate()
        let transport = DispatchFakeTransport { _, n in
            if n == 0 { await gate.wait() }
            return (200, Data(#"{"ok":true}"#.utf8))
        }
        let client = DaemonClient(port: 1, transport: transport), retries = SeatRetries()
        let a = try seat("a", failed: #"{"at":5,"line":"x","session":"s"}"#), later = try seat("a", failed: #"{"at":6,"line":"x","session":"s"}"#)
        let first = Task { await retries.run([a], node: "n1", client: client.onNode("n1")) }
        while transport.lines.isEmpty { await Task.yield() }
        _ = await retries.run([a], node: "n1", client: client.onNode("n1"))
        XCTAssertEqual(transport.lines.count, 1)
        _ = await retries.run([a], node: "n2", client: client.onNode("n2"))
        _ = await retries.run([a, later], node: "n1", client: client.onNode("n1"))
        XCTAssertEqual(transport.lines, ["POST /nodes/n1/terminals/t-a/retry", "POST /nodes/n2/terminals/t-a/retry", "POST /nodes/n1/terminals/t-a/retry"])
        await gate.open()
        _ = await first.value
        // Answered: the same one may be pressed again; whether it still stands is the service's to say.
        _ = await retries.run([a], node: "n1", client: client.onNode("n1"))
        XCTAssertEqual(transport.lines.count, 4)
    }

    /// A service that does not name the session is not asked; one without the route is not typed into by `/input`.
    func testAnOlderServiceIsNotTypedInto() async throws {
        let transport = DispatchFakeTransport { _, _ in (404, Data("404 Not Found".utf8)) }
        let client = DaemonClient(port: 1, transport: transport)
        let old = await SeatRetry.run([try seat("a", failed: #"{"at":5,"line":"x"}"#)], client: client)
        XCTAssertEqual(old, "没有重试 @a：它那台 Mac 的服务版本较旧，请先更新")
        XCTAssertEqual(transport.lines, [])
        let noRoute = await SeatRetry.run([try seat("a", failed: #"{"at":5,"line":"x","session":"s"}"#)], client: client)
        XCTAssertEqual(noRoute, old)
        XCTAssertEqual(transport.lines, ["POST /terminals/t-a/retry"])
        // Another node's: its 404 is JSON, without a code.
        let node = DaemonClient(port: 1, transport: DispatchFakeTransport { _, _ in (404, Data(#"{"error":"not found"}"#.utf8)) }).onNode("n")
        let far = await SeatRetry.run([try seat("a", failed: #"{"at":5,"line":"x","session":"s"}"#)], client: node)
        XCTAssertEqual(far, old)
    }
}

private actor Gate {
    private var opened = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    func wait() async { if !opened { await withCheckedContinuation { waiting.append($0) } } }
    func open() { opened = true; waiting.forEach { $0.resume() }; waiting = [] }
}
