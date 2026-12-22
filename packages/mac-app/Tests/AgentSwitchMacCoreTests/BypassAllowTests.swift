import XCTest
@testable import AgentSwitchMacCore

/// Settings › Agents › Auto-Allow Commands With No Detected Deletion (user #4673): what it shows is what the service has.
@MainActor
final class BypassAllowTests: XCTestCase {
    /// Keeps the setting; `lost`: takes the change and answers with an error; `away`: does not take it.
    private final class Kept: @unchecked Sendable { var on = false; var lost = false; var down = false; var refuse = false; var away = false }

    private func client(_ kept: Kept, node: String? = nil) -> (DaemonClient, StubTransport) {
        let t = StubTransport { request in
            if kept.down { return (502, #"{"error":"node away"}"#) }
            if request.httpMethod == "PUT" {
                if kept.away { return (502, #"{"error":"no answer"}"#) }
                if kept.refuse { return (403, #"{"error":"this is set on the Mac"}"#) }
                kept.on = ((try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any])?["bypassAllow"] as? Bool ?? false
                if kept.lost { kept.lost = false; return (502, #"{"error":"no answer"}"#) }
            }
            return (200, #"{"bypassAllow":\#(kept.on)}"#)
        }
        let here = DaemonClient(port: 4711, transport: t)
        return (node.map { here.onNode($0) } ?? here, t)
    }

    func testReadAndSetOnTheNodeShown() async {
        let kept = Kept(), h = BypassAllowHolder(), (api, t) = client(kept, node: "mini")
        XCTAssertNil(h.set(true, on: "mini", api), "not set before it is read")
        await h.load("mini", api)
        XCTAssertEqual(h.state("mini").on, false)
        let change = h.set(true, on: "mini", api)
        XCTAssertEqual(h.state("mini").setting, true, "known from the click on")
        XCTAssertNil(h.set(false, on: "mini", api), "one at a time")
        await change?.value
        XCTAssertEqual(h.state("mini").on, true)
        XCTAssertNil(h.state("mini").setting)
        XCTAssertTrue(kept.on)
        XCTAssertNil(h.state("").on, "another node's is its own")
        XCTAssertEqual(t.requests.map { "\($0.httpMethod ?? "") \($0.url!.path)" }, ["GET /nodes/mini/settings/terminals", "PUT /nodes/mini/settings/terminals"])
    }

    func testAServiceFromBeforeItShowsNothing() async {
        for body in ["404 Not Found", #"{"error":"not found"}"#] {
            let h = BypassAllowHolder()
            await h.load("", DaemonClient(port: 4711, transport: StubTransport { _ in (404, body) }))
            XCTAssertTrue(h.state("").unsupported)
            XCTAssertNil(h.state("").on)
            XCTAssertNil(h.state("").problem)
        }
    }

    func testAChangeTakenThoughItsAnswerWasLostIsShownAsItIs() async {
        let kept = Kept(), h = BypassAllowHolder(), (api, _) = client(kept)
        await h.load("", api)
        kept.lost = true
        await h.set(true, on: "", api)?.value
        XCTAssertEqual(h.state("").on, true, "on at the service: never shown off")
        XCTAssertNil(h.state("").problem)
    }

    func testARefusalSaysWhyAndNoAnswerSaysItIsNotKnown() async {
        let kept = Kept(), h = BypassAllowHolder(), (api, _) = client(kept)
        await h.load("", api)
        kept.refuse = true
        await h.set(true, on: "", api)?.value
        XCTAssertEqual(h.state("").on, false)
        XCTAssertEqual(h.state("").problem, "Couldn't change this setting: this is set on the Mac")
        // No answer, and still off as it is read again: it may be taken yet.
        kept.refuse = false
        kept.away = true
        await h.set(true, on: "", api)?.value
        XCTAssertEqual(h.state("").on, false)
        XCTAssertEqual(h.state("").problem, BypassAllow.unsure)
        kept.away = false
        // Nor an answer to that: no switch.
        kept.down = true
        await h.set(true, on: "", api)?.value
        XCTAssertNil(h.state("").on)
        XCTAssertEqual(h.state("").problem, BypassAllow.unsure)
        kept.down = false
        await h.load("", api)
        XCTAssertEqual(h.state("").on, false)
        XCTAssertNil(h.state("").problem)
    }

    /// The auditor's (review #4687): the page made anew while the change is on its way reads after it; another node's is
    /// not held up.
    func testAPageMadeAnewDuringAChangeReadsAfterIt() async throws {
        let slow = Slow(), h = BypassAllowHolder()
        let a = DaemonClient(port: 4711, transport: slow).onNode("a")
        await h.load("a", a)
        let change = h.set(true, on: "a", a)
        for _ in 0..<500 { if await slow.waiting { break }; try await Task.sleep(for: .milliseconds(2)) }
        let b = client(Kept(), node: "b").0
        await h.load("b", b)
        XCTAssertEqual(h.state("b").on, false)
        let read = Task { await h.load("a", a) }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(h.state("a").setting, true)
        await slow.finish()
        await change?.value
        await read.value
        XCTAssertEqual(h.state("a").on, true)
        XCTAssertNil(h.state("a").setting)
        let asked = await slow.asked
        XCTAssertEqual(asked, ["GET", "PUT", "GET"])
    }

    private actor Slow: HTTPTransport {
        private var on = false
        private var pending: CheckedContinuation<Void, Never>?
        private(set) var asked: [String] = []
        var waiting: Bool { pending != nil }
        func finish() { pending?.resume(); pending = nil }
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            asked.append(request.httpMethod ?? "")
            if request.httpMethod == "PUT" { await withCheckedContinuation { pending = $0 }; on = true }
            return (try JSONEncoder().encode(TerminalSettings(bypassAllow: on)), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }

    /// Settings' new words are in English (user #4061), with no 。.
    func testItsWords() {
        for text in [BypassAllow.title, BypassAllow.says, BypassAllow.unread, BypassAllow.unset, BypassAllow.unsure] {
            XCTAssertNil(text.range(of: #"\p{Han}|。"#, options: .regularExpression), text)
        }
    }
}
