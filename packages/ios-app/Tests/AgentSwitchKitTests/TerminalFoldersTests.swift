import XCTest
@testable import AgentSwitchKit

/// Lead #4448, #4466.
final class TerminalFoldersTests: XCTestCase {
    private var kept: UserDefaults!
    private let suite = "terminal-folders-tests-\(UUID().uuidString)"

    override func setUp() { kept = UserDefaults(suiteName: suite) }
    override func tearDown() { kept.removePersistentDomain(forName: suite) }

    func testEachMacHasItsOwn() {
        let folders = TerminalFolders(kept)
        folders.keep("~/a", of: "A")
        folders.keep("~/nowhere", of: nil)
        XCTAssertEqual(folders.folder(of: "A"), "~/a")
        XCTAssertEqual(folders.folder(of: "B"), "", "never another's")
        XCTAssertEqual(folders.folder(of: nil), "")
        folders.keep("~/b", of: "B")
        folders.forget("A")
        XCTAssertEqual(folders.folder(of: "A"), "")
        XCTAssertEqual(folders.folder(of: "B"), "~/b")
    }

    func testTheOneKeptBeforeGoesToTheMacFirstOpenedOnAndNoOther() {
        let folders = TerminalFolders(kept)
        kept.set("~/old", forKey: "terminal.folder")
        folders.adopt("A")
        XCTAssertEqual(folders.folder(of: "A"), "~/old")
        folders.adopt("B")
        XCTAssertEqual(folders.folder(of: "B"), "")
        // What a Mac has of its own already is not undone; with no Mac the old one just goes.
        kept.set("~/older", forKey: "terminal.folder")
        folders.adopt("A")
        XCTAssertEqual(folders.folder(of: "A"), "~/old")
        kept.set("~/older", forKey: "terminal.folder")
        folders.adopt(nil)
        XCTAssertNil(kept.string(forKey: "terminal.folder"))
    }
}
