import AgentSwitchKit
import XCTest

/// Folder completion's pure part (path-completion/brief.md): made-up folder names only.
final class PathCompletionTests: XCTestCase {
    private func dir(_ name: String) -> MacFileEntry { MacFileEntry(name: name, kind: .dir) }
    private let home = ["Desktop", "Documents", "dev", "Downloads", ".config"]

    func testSplitAndWhichFolderIsListed() {
        typealias S = PathCompletion.Split
        XCTAssertEqual(PathCompletion.split("/usr/lo"), S(dir: "/usr/", word: "lo", listed: "/usr/"))
        XCTAssertEqual(PathCompletion.split("~/dev/ap"), S(dir: "~/dev/", word: "ap", listed: "~/dev/"))
        XCTAssertEqual(PathCompletion.split("~"), S(dir: "~/", word: "", listed: "~/"))
        XCTAssertEqual(PathCompletion.split("De"), S(dir: "~/", word: "De", listed: "~/"))
        XCTAssertEqual(PathCompletion.split(""), S(dir: "~/", word: "", listed: "~/"))
        XCTAssertEqual(PathCompletion.split("dev/x"), S(dir: "dev/", word: "x", listed: "~/dev/"))
        XCTAssertEqual(PathCompletion.split("~/dev/../Do"), S(dir: "~/dev/../", word: "Do", listed: "~/dev/../"))
        XCTAssertEqual(PathCompletion.split("  ~/De"), S(dir: "~/", word: "De", listed: "~/"), "leading spaces are not matched")
        XCTAssertEqual(PathCompletion.split("~/"), S(dir: "~/", word: "", listed: "~/"))
        XCTAssertNil(PathCompletion.split("~other"))
        XCTAssertNil(PathCompletion.split("~other/x"))
        XCTAssertTrue(PathCompletion.split("~/.co")!.hidden)
        XCTAssertFalse(PathCompletion.split("~/co")!.hidden)
    }

    func testOnlyFoldersAndNeverLocked() {
        let entries = [dir("dev"), MacFileEntry(name: "notes.md", kind: .file), MacFileEntry(name: "keys", kind: .dir, locked: true),
                       MacFileEntry(name: "work", kind: .link, link: .init(target: "/Volumes/w", kind: "dir")),
                       MacFileEntry(name: "todo", kind: .link, link: .init(target: "/x/todo.txt", kind: "file")), dir(".config")]
        XCTAssertEqual(PathCompletion.folders(entries, hidden: false).map(\.name), ["dev", "work"])
        XCTAssertEqual(PathCompletion.folders(entries, hidden: true).map(\.name), ["dev", "work", ".config"])
    }

    func testMatchOrder() {
        let all = PathCompletion.folders(home.map(dir), hidden: false)
        // Empty word: every folder, sorted without regard to case.
        XCTAssertEqual(PathCompletion.match(all, word: "").map(\.name), ["Desktop", "dev", "Documents", "Downloads"])
        // Starts with, as typed.
        XCTAssertEqual(PathCompletion.match(all, word: "D").map(\.name), ["Desktop", "Documents", "Downloads"])
        XCTAssertEqual(PathCompletion.match(all, word: "de").map(\.name), ["dev"])
        // Then starts with, any case.
        XCTAssertEqual(PathCompletion.match(all, word: "do").map(\.name), ["Documents", "Downloads"])
        // Then contains, any case, with where it matched.
        let inner = PathCompletion.match(all, word: "LOAD")
        XCTAssertEqual(inner.map(\.name), ["Downloads"])
        XCTAssertEqual(inner.first?.matched, 4..<8)
        XCTAssertEqual(PathCompletion.match(all, word: "Do").first?.matched, 0..<2)
        XCTAssertTrue(PathCompletion.match(all, word: "zz").isEmpty)
        let hidden = PathCompletion.match(PathCompletion.folders(home.map(dir), hidden: true), word: ".c")
        XCTAssertEqual(hidden.map(\.name), [".config"])
        XCTAssertEqual(hidden.first?.hidden, true)
    }

    func testCommonPrefix() {
        XCTAssertEqual(PathCompletion.commonPrefix(["Documents", "Downloads"]), "Do")
        XCTAssertEqual(PathCompletion.commonPrefix(["Desktop", "dev"]), "De", "compared in any case, the first one's casing")
        XCTAssertEqual(PathCompletion.commonPrefix(["dev"]), "dev")
        XCTAssertEqual(PathCompletion.commonPrefix([]), "")
    }

    func testWhatTabWrites() {
        let all = PathCompletion.folders(home.map(dir), hidden: false)
        func tab(_ text: String) -> PathCompletion.Tab {
            let s = PathCompletion.split(text)!
            return PathCompletion.tab(s, PathCompletion.match(all, word: s.word))
        }
        XCTAssertEqual(tab("~/de"), .accept("~/dev/"))
        XCTAssertEqual(tab("de"), .accept("~/dev/"), "no slash: written under ~/")
        XCTAssertEqual(tab("~"), .extend("~/D"), "Desktop, dev, Documents, Downloads share D in any case")
        XCTAssertEqual(tab("~/Dow"), .accept("~/Downloads/"))
        XCTAssertEqual(tab("~/do"), .cycle, "Documents, Downloads share only what is typed")
        let two = PathCompletion.folders([dir("Projects"), dir("Proposals")], hidden: false)
        XCTAssertEqual(PathCompletion.tab(PathCompletion.split("~/p")!, PathCompletion.match(two, word: "p")), .extend("~/Pro"),
                       "grown to the common prefix, in the first one's casing")
        XCTAssertEqual(tab("~/D"), .cycle, "Desktop, Documents, Downloads share only D")
        XCTAssertEqual(tab("~/zz"), PathCompletion.Tab.none)
        XCTAssertEqual(PathCompletion.accept("Documents", in: PathCompletion.split("~/Do")!), "~/Documents/")
    }
}
