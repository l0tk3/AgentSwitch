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
        let open = TrustCheck(trusted: true, allowed: true, listed: false)
        XCTAssertEqual(NewSessionTrust.box(remote: false, agent: "claude-code", folder: "/a", check: open), .open)
        XCTAssertEqual(NewSessionTrust.box(remote: false, agent: "codex", folder: "/a", check: TrustCheck(trusted: true, allowed: true, listed: true)), .listed)
        XCTAssertEqual(NewSessionTrust.box(remote: false, agent: "claude-code", folder: "~", check: TrustCheck(trusted: false, allowed: false, listed: false)),
                       .refused("The home folder can't be trusted as a whole."))
        // Another node's folder, an agent that never asks, no folder: no box.
        XCTAssertEqual(NewSessionTrust.box(remote: true, agent: "claude-code", folder: "/a", check: open), .hidden)
        XCTAssertEqual(NewSessionTrust.box(remote: false, agent: "opencode", folder: "/a", check: open), .hidden)
        XCTAssertEqual(NewSessionTrust.box(remote: false, agent: "claude-code", folder: "", check: nil), .hidden)
        // Not answered yet (the folder or the agent just changed), or a service that says no `listed`: the user's to
        // tick, and an untick is sent.
        let pending = NewSessionTrust.box(remote: false, agent: "claude-code", folder: "/a", check: nil)
        XCTAssertEqual(pending, .open)
        XCTAssertEqual(NewSessionTrust.request(pending, ticked: false), false)
        XCTAssertEqual(NewSessionTrust.box(remote: false, agent: "claude-code", folder: "/a", check: TrustCheck(trusted: true, allowed: true)), .open)
        // Only an open box unticked says false; everything else leaves it to the service.
        XCTAssertEqual(NewSessionTrust.request(.open, ticked: false), false)
        XCTAssertNil(NewSessionTrust.request(.open, ticked: true))
        XCTAssertNil(NewSessionTrust.request(.listed, ticked: false))
        XCTAssertNil(NewSessionTrust.request(.refused("x"), ticked: false))
        XCTAssertNil(NewSessionTrust.request(.hidden, ticked: false))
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
}
