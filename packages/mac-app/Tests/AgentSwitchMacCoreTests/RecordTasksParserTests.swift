import AgentSwitchMacCore
import XCTest

final class RecordTasksParserTests: XCTestCase {
    func testParsesCompleteAgyUpdateStepsJSON() throws {
        let raw = #"steps: [{"status":"done","title":"Inspect Mach-O GOT"},{"status":"done","title":"Implement HTTP hook"},{"status":"in_progress","title":"Implement UDP ASSOCIATE"},{"status":"pending","title":"Run regression suite"}]"#
        let summary = try XCTUnwrap(RecordDisplay.parseTasks(raw))
        XCTAssertFalse(summary.truncated)
        XCTAssertEqual(summary.doneCount, 2)
        XCTAssertEqual(summary.totalCount, 4)
        XCTAssertEqual(summary.activeTitle, "Implement UDP ASSOCIATE")
        XCTAssertEqual(summary.headline, "2/4 done · Implement UDP ASSOCIATE")
        XCTAssertEqual(summary.items.map(\.status), [.done, .done, .inProgress, .pending])
    }

    func testRecoversTruncatedAgyStepsJSON() throws {
        // Matches real truncated agy step text from user screenshot (#6931).
        let raw = #"steps: [{"status":"done","title":"Inspect Mach-O GOT and build toolchain"},{"status":"done","title":"Implement config, HTTP hook, and model override"},{"status":"in_progress",..."#
        let summary = try XCTUnwrap(RecordDisplay.parseTasks(raw))
        XCTAssertTrue(summary.truncated)
        XCTAssertTrue(summary.trailingInProgress)
        XCTAssertEqual(summary.doneCount, 2)
        XCTAssertEqual(summary.totalCount, 2)
        XCTAssertEqual(summary.headline, "2/2+ done · in progress…")
        XCTAssertEqual(summary.items[0].title, "Inspect Mach-O GOT and build toolchain")
        XCTAssertEqual(summary.items[1].title, "Implement config, HTTP hook, and model override")
    }

    func testParsesTodoWriteAndRejectsPlainHumanText() throws {
        let todoWrite = #"todos: [{"status":"completed","content":"Fix parser"},{"status":"failed","content":"Verify CI"},{"status":"skipped","content":"Legacy path"}]"#
        let summary = try XCTUnwrap(RecordDisplay.parseTasks(todoWrite))
        XCTAssertFalse(summary.truncated)
        XCTAssertEqual(summary.doneCount, 1)
        XCTAssertEqual(summary.totalCount, 3)
        XCTAssertEqual(summary.headline, "1/3 done")
        XCTAssertEqual(summary.items.map(\.status), [.done, .failed, .skipped])

        XCTAssertNil(RecordDisplay.parseTasks("3/5 tasks completed"))
        XCTAssertNil(RecordDisplay.parseTasks(""))
    }

    func testParsesWrapperObjectAndEscapedBracesInTruncatedJSON() throws {
        let wrapped = #"{"steps":[{"status":"done","title":"Fix {foo} and \"bar\""},{"status":"in_progress","title":"Ship patch"}]}"#
        let complete = try XCTUnwrap(RecordDisplay.parseTasks(wrapped))
        XCTAssertFalse(complete.truncated)
        XCTAssertEqual(complete.items.count, 2)
        XCTAssertEqual(complete.items[0].title, #"Fix {foo} and "bar""#)
        XCTAssertEqual(complete.headline, "1/2 done · Ship patch")

        let truncatedWrapped = #"{"steps":[{"status":"done","title":"Handle {a} and \"b\""},{"status":"pending","title":"Next""#
        let partial = try XCTUnwrap(RecordDisplay.parseTasks(truncatedWrapped))
        XCTAssertTrue(partial.truncated)
        XCTAssertFalse(partial.trailingInProgress)
        XCTAssertEqual(partial.items.count, 1)
        XCTAssertEqual(partial.items[0].title, #"Handle {a} and "b""#)
        XCTAssertEqual(partial.headline, "1/1+ done…")
    }
}
