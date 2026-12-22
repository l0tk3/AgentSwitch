import XCTest
@testable import AgentSwitchKit

/// `Trust This Folder`: the Mac's rules (its `TrustedFoldersTests`), as Android's `SessionTrustTests`.
final class SessionTrustTests: XCTestCase {
    private typealias Box = NewSessionTrust.Box

    private func box(_ check: TrustCheck?, answered: Bool = true, agent: String = "codex", folder: String = "~/p") -> NewSessionTrust.Box {
        NewSessionTrust.box(agent: agent, folder: folder, answered: answered, check: check)
    }

    func testTheBoxIsWhatTheServiceSays() {
        XCTAssertEqual(box(TrustCheck(trusted: true, allowed: true, listed: false)), .open)
        XCTAssertEqual(box(TrustCheck(trusted: true, allowed: true, listed: true)), .listed)
        XCTAssertEqual(box(TrustCheck(trusted: false, allowed: false, listed: false)), .refused)
        // A service from before `listed`, one that refuses a phone, or none that answers.
        XCTAssertEqual(box(TrustCheck(trusted: true, allowed: true)), .unsure)
        XCTAssertEqual(box(nil), .unsure)
        XCTAssertEqual(box(nil, answered: false), .checking)
        XCTAssertEqual(box(nil, agent: "opencode"), .hidden)
        XCTAssertEqual(box(nil, folder: ""), .hidden)
        for agent in ["claude-code", "codex", "grok", "agy", "pi"] { XCTAssertTrue(NewSessionTrust.asks(agent), agent) }
        XCTAssertEqual(NewSessionTrust.note(.refused), "This folder can't be trusted as a whole.")
        XCTAssertEqual(NewSessionTrust.note(.unsure), "Update the service on this Mac to change this.")
    }

    func testUncheckedIsAskedOnlyWhereItHolds() {
        XCTAssertEqual(NewSessionTrust.request(.open, ticked: false), false)
        for box in Box.allCases {
            XCTAssertNil(NewSessionTrust.request(box, ticked: true), "\(box)")
            if box != .open { XCTAssertNil(NewSessionTrust.request(box, ticked: false), "\(box)") }
        }
        // Taken off, then a folder it is not known of: nothing starts, and the tick may be put back.
        for box in [Box.checking, .unsure] {
            XCTAssertTrue(NewSessionTrust.blocks(box, ticked: false))
            XCTAssertTrue(NewSessionTrust.mayToggle(box, ticked: false))
            XCTAssertFalse(NewSessionTrust.blocks(box, ticked: true))
            XCTAssertFalse(NewSessionTrust.mayToggle(box, ticked: true))
        }
        for box in [Box.listed, .refused] {
            XCTAssertFalse(NewSessionTrust.blocks(box, ticked: false) || NewSessionTrust.mayToggle(box, ticked: false))
        }
        XCTAssertTrue(NewSessionTrust.shownTicked(.listed, ticked: false))
        XCTAssertFalse(NewSessionTrust.shownTicked(.refused, ticked: true))
    }

    func testAnAnswerIsOfTheAgentAndTheFolderItWasAskedOf() {
        var trust = FolderTrust()
        let here = FolderTrust.Asked(agent: "codex", folder: " ~/p ")
        XCTAssertEqual(here.folder, "~/p")
        XCTAssertEqual(trust.box(here), .checking)
        XCTAssertFalse(trust.blocks(here), "ticked: started and trusted, as it always was")
        trust.took(TrustCheck(allowed: true, listed: false), of: here)
        trust.ticked = false
        XCTAssertEqual(trust.request(here), false)
        XCTAssertFalse(trust.blocks(here))
        for other in [FolderTrust.Asked(agent: "codex", folder: "~/q"), .init(agent: "claude-code", folder: "~/p")] {
            XCTAssertEqual(trust.box(other), .checking)
            XCTAssertTrue(trust.blocks(other))
            XCTAssertNil(trust.request(other))
        }
        trust.took(nil, of: here)
        XCTAssertEqual(trust.box(here), .unsure)
        XCTAssertTrue(trust.blocks(here))
    }

    func testItIsAskedWithThePathAsWritten() async throws {
        let transport = FakeTransport { req, _ in (Data(#"{"trusted":true,"allowed":true,"listed":false}"#.utf8), httpResponse(req.url, status: 200)) }
        let api = AgentSwitchAPI(endpoints: FixedEndpoint(APIEndpoint(host: "192.168.1.5", port: 4713, kind: .lan)), transport: transport, token: "tok")
        let check = try await api.trustCheck(cwd: "~/c++ notes", harness: "codex")
        XCTAssertEqual(check, TrustCheck(trusted: true, allowed: true, listed: false))
        let url = try XCTUnwrap(transport.requests.first?.url)
        XCTAssertEqual(url.path, "/settings/trusted-folders/check")
        XCTAssertEqual(url.query(percentEncoded: true), "cwd=~/c%2B%2B%20notes&harness=codex")
    }

    func testTheRequestSaysItOnlyWhenTakenOff() throws {
        func sent(_ trust: Bool?) throws -> [String: Any]? {
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(NewTerminalRequest(harness: "codex", cwd: "~/p", trust: trust))) as? [String: Any]
        }
        XCTAssertEqual(try sent(false)?["trust"] as? Bool, false)
        XCTAssertNil(try sent(nil)?["trust"])
    }
}
