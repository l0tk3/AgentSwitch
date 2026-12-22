import XCTest
@testable import AgentSwitchKit

/// Review #4384: two settings changed one right after the other are both kept, though the first answers late.
@MainActor
final class OneAtATimeTests: XCTestCase {
    private actor Gate {
        private var opened = false
        private var waiting: [CheckedContinuation<Void, Never>] = []
        func wait() async { if !opened { await withCheckedContinuation { waiting.append($0) } } }
        func open() { opened = true; waiting.forEach { $0.resume() }; waiting = [] }
    }

    func testAChangeStartsFromWhatTheOneBeforeLeft() async {
        let line = OneAtATime(), gate = Gate()
        var shown: Set<String> = [], sent: [Set<String>] = []
        func change(_ name: String, held: Bool = false) async {
            await line.run {
                let next = shown.union([name])
                sent.append(next)
                if held { await gate.wait() }
                shown = next
            }
        }
        let first = Task { await change("direct", held: true) }
        while sent.isEmpty { await Task.yield() }
        let second = Task { await change("dns") }
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(sent, [["direct"]], "the second is not sent before the first is answered")
        await gate.open()
        await first.value
        await second.value
        XCTAssertEqual(sent, [["direct"], ["direct", "dns"]])
        XCTAssertEqual(shown, ["direct", "dns"])
    }

    /// A failure's words stay: nothing asked before it answers after it.
    func testAnswersComeInTheOrderAsked() async {
        let line = OneAtATime(), gate = Gate()
        var error: String?
        var begun = false
        let update = Task { await line.run { begun = true; await gate.wait(); error = nil } }
        while !begun { await Task.yield() }
        let refused = Task { await line.run { error = "400" } }
        for _ in 0..<50 { await Task.yield() }
        await gate.open()
        await update.value
        await refused.value
        XCTAssertEqual(error, "400")
        let value = await line.run { 7 }
        XCTAssertEqual(value, 7, "and it goes on")
    }

    func testRowsMovedAreThoseShownWhateverTheListIsByThen() {
        let shown = ["a", "b", "c", "d"]
        func moved(_ from: IndexSet, _ to: Int, on list: [String]) -> [String] {
            var now = list
            RowsMoved(from, to: to, in: shown).apply(to: &now)
            return now
        }
        XCTAssertEqual(moved([0], 3, on: shown), ["b", "c", "a", "d"])
        XCTAssertEqual(moved([3], 0, on: shown), ["d", "a", "b", "c"])
        XCTAssertEqual(moved([0, 2], 4, on: shown), ["b", "d", "a", "c"])
        XCTAssertEqual(moved([1], 1, on: shown), shown)
        XCTAssertEqual(moved([2], 1, on: ["b", "c", "d"]), ["c", "b", "d"], "a deleted meanwhile")
        XCTAssertEqual(moved([0], 1, on: ["b", "c"]), ["b", "c"], "the one moved deleted meanwhile")
        XCTAssertEqual(moved([0], 3, on: ["a", "b", "c"]), ["b", "c", "a"], "the one it goes before deleted meanwhile")
    }
}
