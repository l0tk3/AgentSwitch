import XCTest
@testable import AgentSwitchMacCore

/// Folder paths completed as zsh does (user #310, path-completion/brief.md). Made-up folder names only.
final class PathCompletionTests: XCTestCase {
    private let home = ["Desktop", "Documents", "dev", "Downloads", ".config", "Music"]

    func testSplit() {
        XCTAssertEqual(PathCompletion.split("~/Desktop/Pro"), .init(head: "~/Desktop/", folder: "~/Desktop/", word: "Pro"))
        XCTAssertEqual(PathCompletion.split("/tmp/"), .init(head: "/tmp/", folder: "/tmp/", word: ""))
        XCTAssertEqual(PathCompletion.split("~"), .init(head: "~/", folder: "~", word: ""))
        XCTAssertEqual(PathCompletion.split("Des"), .init(head: "~/", folder: "~", word: "Des"))
        XCTAssertEqual(PathCompletion.split(""), .init(head: "~/", folder: "~", word: ""))
        XCTAssertEqual(PathCompletion.split("dev/ap"), .init(head: "~/dev/", folder: "~/dev/", word: "ap"))
        XCTAssertEqual(PathCompletion.split("  /a/b"), .init(head: "/a/", folder: "/a/", word: "b"))
    }

    func testMatchesInZshOrder() {
        XCTAssertEqual(PathCompletion.matches(home, word: "D"), ["Desktop", "Documents", "Downloads"])
        XCTAssertEqual(PathCompletion.matches(home, word: "d"), ["dev"])
        // Nothing as typed: whatever the case.
        XCTAssertEqual(PathCompletion.matches(home, word: "do"), ["Documents", "Downloads"])
        // Nothing starting with it: holding it.
        XCTAssertEqual(PathCompletion.matches(home, word: "sic"), ["Music"])
        XCTAssertEqual(PathCompletion.matches(home, word: "zz"), [])
        XCTAssertEqual(PathCompletion.matches(["b", "A", "c"], word: ""), ["A", "b", "c"])
    }

    func testCaseFoldedWhenNoneAsTyped() {
        XCTAssertEqual(PathCompletion.matches(["Desktop", "Documents"], word: "de"), ["Desktop"])
    }

    func testCommonPrefix() {
        XCTAssertEqual(PathCompletion.commonPrefix(["Documents", "Downloads"]), "Do")
        XCTAssertEqual(PathCompletion.commonPrefix(["Desktop"]), "Desktop")
        XCTAssertEqual(PathCompletion.commonPrefix(["app", "APPS"]), "app")
        XCTAssertEqual(PathCompletion.commonPrefix([]), "")
    }

    func testTab() {
        XCTAssertEqual(PathCompletion.tab("~/Des", matches: ["Desktop"]), .write("~/Desktop/"))
        XCTAssertEqual(PathCompletion.tab("Des", matches: ["Desktop"]), .write("~/Desktop/"))
        XCTAssertEqual(PathCompletion.tab("~/D", matches: ["Documents", "Downloads"]), .write("~/Do"))
        XCTAssertEqual(PathCompletion.tab("~/do", matches: ["Documents", "Downloads"]), .write("~/Do"))
        XCTAssertEqual(PathCompletion.tab("~/Do", matches: ["Documents", "Downloads"]), .cycle)
        XCTAssertEqual(PathCompletion.tab("~/", matches: ["Desktop", "Music"]), .cycle)
        XCTAssertEqual(PathCompletion.tab("~/zz", matches: []), .none)
        // Matched by holding the word: the start they share is written all the same, as zsh's matcher does.
        XCTAssertEqual(PathCompletion.tab("~/o", matches: ["Documents", "Downloads"]), .write("~/Do"))
        XCTAssertEqual(PathCompletion.tab("~/si", matches: ["Music", "Basic"]), .cycle)
    }

    func testTakenAndMatchedRange() {
        XCTAssertEqual(PathCompletion.taken("dev", head: "/a/"), "/a/dev/")
        let name = "Music"
        XCTAssertEqual(PathCompletion.matchedRange(name, word: "SIC").map { String(name[$0]) }, "sic")
        XCTAssertNil(PathCompletion.matchedRange(name, word: ""))
    }
}
