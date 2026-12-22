import XCTest
@testable import AgentSwitchMacCore

final class TrustedFoldersTests: XCTestCase {
    func testAddRemoveAndCover() throws {
        let list = TrustedFolders(folders: ["/Users/me/work"])
        XCTAssertEqual(list.adding("/Users/me/work/").folders, ["/Users/me/work"])
        XCTAssertEqual(list.adding("/Users/me/other").folders, ["/Users/me/work", "/Users/me/other"])
        XCTAssertEqual(list.removing("/Users/me/work/").folders, [])
        XCTAssertTrue(list.covers("/Users/me/work"))
        XCTAssertTrue(list.covers("/Users/me/work/app/src"))
        XCTAssertFalse(list.covers("/Users/me/workshop"))
        let decoded = try JSONDecoder().decode(TrustedFolders.self, from: Data(#"{"folders":["/a"]}"#.utf8))
        XCTAssertEqual(decoded.folders, ["/a"])
    }

    /// Lead #4188: the `Trust This Folder` box under a channel's new session, and what the start request carries.
    func testNewSessionTrustBox() throws {
        func box(agent: String = "claude-code", remote: Bool = false, folder: String = "/a", answered: Bool = true, _ check: TrustCheck?) -> NewSessionTrust.Box {
            NewSessionTrust.box(remote: remote, agent: agent, folder: folder, answered: answered, check: check)
        }
        let open = TrustCheck(trusted: true, allowed: true, listed: false)
        XCTAssertEqual(box(open), .open)
        XCTAssertEqual(box(agent: "codex", TrustCheck(trusted: true, allowed: true, listed: true)), .listed)
        XCTAssertEqual(box(agent: "pi", open), .open, "pi asks too since 1.10")
        XCTAssertEqual(box(folder: "~", TrustCheck(trusted: false, allowed: false, listed: false)), .refused)
        XCTAssertEqual(NewSessionTrust.note(.refused), "This folder can't be trusted as a whole.")
        // Another node's folder, an agent that never asks, no folder: no box.
        XCTAssertEqual(box(remote: true, open), .hidden)
        XCTAssertEqual(box(agent: "opencode", open), .hidden)
        XCTAssertEqual(box(folder: "", nil), .hidden)
        // A service that says no `listed` trusts the folder whatever it is sent, and one that did not answer may
        // (review #4200): the tick cannot be taken off.
        XCTAssertEqual(box(TrustCheck(trusted: true, allowed: true)), .unsure)
        XCTAssertEqual(box(nil), .unsure)
        XCTAssertEqual(box(answered: false, open), .checking, "an answer about another folder is not this one's")
        XCTAssertEqual(NewSessionTrust.note(.unsure), "Update the service on this Mac to change this.")
        for unknown in [NewSessionTrust.Box.unsure, .checking] {
            XCTAssertFalse(NewSessionTrust.mayToggle(unknown, ticked: true))
            XCTAssertTrue(NewSessionTrust.shownTicked(unknown, ticked: true))
            XCTAssertFalse(NewSessionTrust.blocks(unknown, ticked: true))
            // Taken off for the folder before: shown so, nothing started, and it can be put back.
            XCTAssertFalse(NewSessionTrust.shownTicked(unknown, ticked: false))
            XCTAssertTrue(NewSessionTrust.blocks(unknown, ticked: false))
            XCTAssertTrue(NewSessionTrust.mayToggle(unknown, ticked: false))
        }
        for known in [NewSessionTrust.Box.hidden, .open, .listed, .refused] { XCTAssertFalse(NewSessionTrust.blocks(known, ticked: false)) }
        XCTAssertFalse(NewSessionTrust.mayToggle(.listed, ticked: false))
        XCTAssertFalse(NewSessionTrust.mayToggle(.refused, ticked: false))
        XCTAssertTrue(NewSessionTrust.shownTicked(.listed, ticked: false))
        XCTAssertFalse(NewSessionTrust.shownTicked(.refused, ticked: true))
        // Only an open box unticked says false; everything else leaves it to the service.
        XCTAssertEqual(NewSessionTrust.request(.open, ticked: false), false)
        XCTAssertNil(NewSessionTrust.request(.open, ticked: true))
        for other in [NewSessionTrust.Box.hidden, .listed, .refused] { XCTAssertNil(NewSessionTrust.request(other, ticked: false)) }
        // `listed` is read when said, nil from a service before it.
        let old = try JSONDecoder().decode(TrustCheck.self, from: Data(#"{"trusted":true,"allowed":true}"#.utf8))
        XCTAssertNil(old.listed)
        XCTAssertEqual(try JSONDecoder().decode(TrustCheck.self, from: Data(#"{"trusted":true,"allowed":true,"listed":true}"#.utf8)).listed, true)
        // `trust` is sent only as false.
        let off = try JSONSerialization.jsonObject(with: JSONEncoder().encode(NewTerminalRequest(harness: "codex", cwd: "~/p", trust: false))) as? [String: Any]
        XCTAssertEqual(off?["trust"] as? Bool, false)
        let left = try JSONSerialization.jsonObject(with: JSONEncoder().encode(NewTerminalRequest(harness: "codex", cwd: "~/p"))) as? [String: Any]
        XCTAssertNil(left?["trust"])
    }

    /// Review #4220: a `+` left as it is reads as a space in the service, so `/demo/C++` was checked as `/demo/C`.
    func testAPathIsAskedWhole() async throws {
        let sent = SentQueries()
        let client = DaemonClient(port: 1, transport: sent)
        _ = try await client.trustCheck("/demo/C++ & 示例", harness: "codex")
        _ = try? await client.terminalFiles(id: "t1", query: "a+b")
        let queries = await sent.queries
        XCTAssertEqual(queries, ["cwd=/demo/C%2B%2B%20%26%20%E7%A4%BA%E4%BE%8B&harness=codex", "q=a%2Bb"])
    }
}

private actor SentQueries: HTTPTransport {
    private(set) var queries: [String] = []
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        queries.append(request.url?.query(percentEncoded: true) ?? "")
        return (Data(#"{"trusted":true,"allowed":true,"listed":false,"files":[]}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}
