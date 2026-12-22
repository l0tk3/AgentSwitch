import XCTest
@testable import AgentSwitchMacCore

/// Settings › Agents › Auto-Allow Commands That Don't Delete (user #4673): what it shows is what the service has.
@MainActor
final class BypassAllowTests: XCTestCase {
    /// Keeps the setting; `lost`: takes the change and answers with an error.
    private final class Kept: @unchecked Sendable { var on = false; var lost = false; var down = false; var refuse = false }

    private func client(_ kept: Kept, node: String? = nil) -> (DaemonClient, StubTransport) {
        let t = StubTransport { request in
            if kept.down { return (502, #"{"error":"node away"}"#) }
            if request.httpMethod == "PUT" {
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
        XCTAssertNil(h.on)
        await h.set(true, api)
        XCTAssertTrue(t.requests.isEmpty, "not set before it is read")
        await h.load(api)
        XCTAssertEqual(h.on, false)
        await h.set(true, api)
        XCTAssertEqual(h.on, true)
        XCTAssertNil(h.setting)
        XCTAssertTrue(kept.on)
        XCTAssertEqual(t.requests.map { "\($0.httpMethod ?? "") \($0.url!.path)" }, ["GET /nodes/mini/settings/terminals", "PUT /nodes/mini/settings/terminals"])
    }

    func testAServiceFromBeforeItShowsNothing() async {
        for body in ["404 Not Found", #"{"error":"not found"}"#] {
            let h = BypassAllowHolder()
            await h.load(DaemonClient(port: 4711, transport: StubTransport { _ in (404, body) }))
            XCTAssertTrue(h.unsupported)
            XCTAssertNil(h.on)
            XCTAssertNil(h.problem)
        }
    }

    func testAChangeTakenThoughItsAnswerWasLostIsShownAsItIs() async {
        let kept = Kept(), h = BypassAllowHolder(), (api, _) = client(kept)
        await h.load(api)
        kept.lost = true
        await h.set(true, api)
        XCTAssertEqual(h.on, true, "on at the service: never shown off")
        XCTAssertNil(h.problem)
    }

    func testARefusalSaysWhyAndNothingKnownShowsNoSwitch() async {
        let kept = Kept(), h = BypassAllowHolder(), (api, _) = client(kept)
        await h.load(api)
        kept.refuse = true
        await h.set(true, api)
        XCTAssertEqual(h.on, false)
        XCTAssertEqual(h.problem, "Couldn't change this setting: this is set on the Mac")
        kept.down = true
        await h.set(true, api)
        XCTAssertNil(h.on)
        XCTAssertNotNil(h.problem)
        kept.down = false
        await h.load(api)
        XCTAssertEqual(h.on, false)
        XCTAssertNil(h.problem)
    }

    /// Settings' new words are in English (user #4061), with no 。.
    func testItsWords() {
        for text in [BypassAllow.title, BypassAllow.says, BypassAllow.unread, BypassAllow.unset] {
            XCTAssertNil(text.range(of: #"\p{Han}|。"#, options: .regularExpression), text)
        }
    }
}
