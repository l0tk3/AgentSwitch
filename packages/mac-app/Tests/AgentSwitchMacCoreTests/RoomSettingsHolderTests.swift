import XCTest
@testable import AgentSwitchMacCore

/// Settings › Channels' Safeguard Rewind (lead #2493), kept past the page: what is read and set on the node shown, and
/// the answers that come too late — the races the Models sheet's had answered (review #2302, #2303, #2304, #2317).
@MainActor
final class RoomSettingsHolderTests: XCTestCase {
    /// Calls held until answered, in the order they were made.
    @MainActor final class Held {
        private(set) var calls = 0
        private var waiting: [CheckedContinuation<RoomSettings, Error>] = []
        var open: Int { waiting.count }

        func call() async throws -> RoomSettings {
            calls += 1
            return try await withCheckedThrowingContinuation { waiting.append($0) }
        }

        func answer(_ result: Result<RoomSettings, Error>, at index: Int = 0) { waiting.remove(at: index).resume(with: result) }
    }

    private func until(_ what: @autoclosure () -> Bool, _ line: UInt = #line) async {
        for _ in 0..<200 where !what() { await Task.yield() }
        XCTAssertTrue(what(), "never came", line: line)
    }

    private let stop = RoomSettings(safeguardRewind: .stop)
    private let fallback = RoomSettings(safeguardRewind: .fallback)

    func testReadShownAndAServiceFromBeforeLeftOut() async {
        let holder = RoomSettingsHolder()
        await holder.load("") { RoomSettings(safeguardRewind: .fallback) }
        XCTAssertEqual(holder.settings, fallback)
        XCTAssertFalse(holder.unsupported)
        XCTAssertNil(holder.problem)
        for old in [DaemonError.http(status: 404, message: "not found"), .notSupported("/rooms/settings")] {
            await holder.load("old-\(old)") { throw old }
            XCTAssertNil(holder.settings)
            XCTAssertTrue(holder.unsupported)
            XCTAssertNil(holder.problem, "a service from before them is not a failure")
        }
        await holder.load("down") { throw DaemonError.http(status: 503, message: "busy") }
        XCTAssertFalse(holder.unsupported)
        XCTAssertEqual(holder.problem, "服务返回 503：busy")
    }

    func testAChangeShowsAtOnceOneAtATime() async {
        let holder = RoomSettingsHolder(), write = Held()
        await holder.load("") { RoomSettings(safeguardRewind: .stop) }
        holder.set(.fallback, on: "", write: write.call)
        XCTAssertEqual(holder.picked, .fallback)
        XCTAssertTrue(holder.saving)
        await until(write.open == 1)
        // Another while it is on its way: not asked (review #2304: two crossed and the service kept the other).
        holder.set(.stop, on: "", write: write.call)
        await Task.yield()
        XCTAssertEqual(write.calls, 1)
        write.answer(.success(fallback))
        await until(!holder.saving)
        XCTAssertEqual(holder.settings, fallback)
        XCTAssertEqual(holder.picked, .fallback)
    }

    /// Wait for Unsent Text (lead #4153): shown at once, one change at a time with Rewind too, refused kept as it was;
    /// a service from before it (no field) offers nothing to set.
    func testWaitForUnsentTextSetsOnlyWhatItCanOneAtATime() async {
        let holder = RoomSettingsHolder(), write = Held()
        await holder.load("") { RoomSettings(safeguardRewind: .stop, holdForDraft: true) }
        XCTAssertEqual(holder.holdForDraft, true)
        holder.setHoldForDraft(false, on: "", write: write.call)
        XCTAssertEqual(holder.holdForDraft, false, "shown at once")
        XCTAssertTrue(holder.saving)
        XCTAssertEqual(holder.picked, .stop, "Rewind as it was")
        await until(write.open == 1)
        holder.set(.fallback, on: "", write: write.call)
        holder.setHoldForDraft(true, on: "", write: write.call)
        await Task.yield()
        XCTAssertEqual(write.calls, 1, "nothing else while one is on its way")
        write.answer(.success(RoomSettings(safeguardRewind: .stop, holdForDraft: false)))
        await until(!holder.saving)
        XCTAssertEqual(holder.holdForDraft, false)
        // Refused: what the service has is shown again.
        holder.setHoldForDraft(true, on: "", write: write.call)
        await until(write.open == 1)
        write.answer(.failure(DaemonError.http(status: 500, message: "no")))
        await until(!holder.saving)
        XCTAssertEqual(holder.holdForDraft, false)
        XCTAssertNotNil(holder.problem)
        // A service from before it.
        let old = RoomSettingsHolder()
        await old.load("") { RoomSettings(safeguardRewind: .stop) }
        XCTAssertNil(old.holdForDraft)
        old.setHoldForDraft(false, on: "", write: write.call)
        await Task.yield()
        XCTAssertEqual(write.calls, 2, "nothing to set")
        XCTAssertFalse(old.saving)
    }

    /// Reduce Interruptions (#5424, #6044): shown optimistically, serialized with other settings, reverted on failure, and works in demo mode.
    func testQuietMentionsSetsOneAtATimeAndRevertsOnFailure() async {
        XCTAssertEqual(QuietMentions.says, "Only @you for major decisions or blockers. Individual channels can override this.")
        XCTAssertFalse(QuietMentions.says.localizedCaseInsensitiveContains("direct replies"))
        let holder = RoomSettingsHolder(), write = Held()
        await holder.load("") { RoomSettings(safeguardRewind: .stop, holdForDraft: true, quietMentions: false) }
        XCTAssertEqual(holder.quietMentions, false)
        holder.setQuietMentions(true, on: "", write: write.call)
        XCTAssertEqual(holder.quietMentions, true, "shown at once")
        XCTAssertTrue(holder.saving)
        await until(write.open == 1)
        // Concurrent changes to other settings wait until in-flight change settles.
        holder.set(.fallback, on: "", write: write.call)
        holder.setHoldForDraft(false, on: "", write: write.call)
        holder.setQuietMentions(false, on: "", write: write.call)
        await Task.yield()
        XCTAssertEqual(write.calls, 1)
        write.answer(.success(RoomSettings(safeguardRewind: .stop, holdForDraft: true, quietMentions: true)))
        await until(!holder.saving)
        XCTAssertEqual(holder.quietMentions, true)
        XCTAssertNil(holder.problem)

        // Refused: reverts to server state and surfaces error.
        holder.setQuietMentions(false, on: "", write: write.call)
        await until(write.open == 1)
        write.answer(.failure(DaemonError.http(status: 400, message: "bad request")))
        await until(!holder.saving)
        XCTAssertEqual(holder.quietMentions, true)
        XCTAssertNotNil(holder.problem)

        // Demo mode mutates locally without hitting the network.
        let demo = RoomSettingsHolder()
        demo.demo(RoomSettings(quietMentions: false))
        demo.show("")
        demo.setQuietMentions(true, on: "") { XCTFail("demo must not write"); return RoomSettings() }
        XCTAssertEqual(demo.quietMentions, true)
        XCTAssertFalse(demo.saving)
    }

    func testAChangeRefusedSaysWhyAndKeepsWhatWasThere() async {
        let holder = RoomSettingsHolder(), write = Held()
        await holder.load("") { RoomSettings(safeguardRewind: .stop) }
        holder.set(.fallback, on: "", write: write.call)
        await until(write.open == 1)
        write.answer(.failure(DaemonError.http(status: 503, message: "busy")))
        await until(!holder.saving)
        XCTAssertEqual(holder.picked, .stop)
        XCTAssertEqual(holder.problem, "服务返回 503：busy")
    }

    /// Review #2302: a node left, its late answer not written over the one shown.
    func testALateAnswerOfANodeLeftIsNotTaken() async {
        let holder = RoomSettingsHolder(), readA = Held()
        let a = Task { await holder.load("a", read: readA.call) }
        await until(readA.open == 1)
        await holder.load("b") { RoomSettings(safeguardRewind: .fallback) }
        readA.answer(.failure(DaemonError.unreachable("gone")))
        await a.value
        XCTAssertEqual(holder.shown, "b")
        XCTAssertEqual(holder.settings, fallback)
        XCTAssertNil(holder.problem)
    }

    /// Review #2303: two reads of one node, the one asked first answering last.
    func testAnEarlierReadAnsweringLastIsDropped() async {
        let holder = RoomSettingsHolder(), read = Held()
        let first = Task { await holder.load("a", read: read.call) }
        await until(read.open == 1)
        holder.show("b")
        let second = Task { await holder.load("a", read: read.call) }
        await until(read.open == 2)
        read.answer(.success(fallback), at: 1)
        await second.value
        read.answer(.success(stop))
        await first.value
        XCTAssertEqual(holder.settings, fallback)
    }

    /// Review #2304, #2317: a change on its way to a node, the node left and come back to (or the page made anew): the
    /// read waits for it, and meanwhile the choice shown is the one on its way; another node's need not wait.
    func testAReadWaitsForTheChangeOnItsWayToItsNode() async {
        let holder = RoomSettingsHolder(), write = Held(), readA = Held()
        await holder.load("a") { RoomSettings(safeguardRewind: .stop) }
        holder.set(.fallback, on: "a", write: write.call)
        await until(write.open == 1)
        await holder.load("b") { RoomSettings(safeguardRewind: .stop) }
        XCTAssertFalse(holder.saving, "b has nothing on its way")
        XCTAssertEqual(holder.picked, .stop)
        let back = Task { await holder.load("a", read: readA.call) }
        await Task.yield()
        XCTAssertEqual(readA.calls, 0, "not read before the change is answered")
        XCTAssertTrue(holder.saving)
        XCTAssertEqual(holder.picked, .fallback)
        write.answer(.success(fallback))
        await until(readA.open == 1)
        readA.answer(.success(fallback))
        await back.value
        XCTAssertFalse(holder.saving)
        XCTAssertEqual(holder.settings, fallback)
    }

    /// Review #2521: the page seen again reads again, and takes what the service says now (the phone changed it).
    func testReadAgainTheNodeShownTakesWhatItSaysNow() async {
        let holder = RoomSettingsHolder(), read = Held()
        await holder.load("") { RoomSettings(safeguardRewind: .stop) }
        let again = Task { await holder.load("", read: read.call) }
        await until(read.open == 1)
        XCTAssertEqual(holder.picked, .stop, "what was read stays while it is read again")
        read.answer(.success(fallback))
        await again.value
        XCTAssertEqual(holder.settings, fallback)
    }

    /// A reading given up (its page closed, or left for another): its failure is not said.
    func testAReadingGivenUpSaysNothing() async {
        let holder = RoomSettingsHolder(), read = Held()
        await holder.load("") { RoomSettings(safeguardRewind: .stop) }
        let given = Task { await holder.load("", read: read.call) }
        await until(read.open == 1)
        given.cancel()
        read.answer(.failure(DaemonError.unreachable("cancelled")))
        await given.value
        XCTAssertNil(holder.problem)
        XCTAssertEqual(holder.settings, stop)
    }

    /// Review #2522: a node no longer paired is not shown; this Mac is.
    func testANodeNoLongerListedIsThisMac() {
        XCTAssertEqual(RoomSettingsHolder.kept("a", among: ["a", "b"]), "a")
        XCTAssertEqual(RoomSettingsHolder.kept("a", among: ["b"]), "")
        XCTAssertEqual(RoomSettingsHolder.kept("a", among: []), "")
        XCTAssertEqual(RoomSettingsHolder.kept("", among: []), "")
    }

    func testTheDesignPreviewAsksNothing() async {
        let holder = RoomSettingsHolder()
        holder.demo(stop)
        await holder.load("") { XCTFail("asked"); return RoomSettings() }
        holder.set(.fallback, on: "") { XCTFail("asked"); return RoomSettings() }
        XCTAssertEqual(holder.settings, fallback)
        XCTAssertFalse(holder.saving)
    }

    func testWaitForUnsentTextSaysWhatLeadGave() {
        XCTAssertEqual(HoldForDraft.title, "Wait for Unsent Text")
        XCTAssertEqual(HoldForDraft.says(true), "Messages wait while an agent's input box has text you haven't sent.")
        XCTAssertEqual(HoldForDraft.says(false), "Messages are typed in right away, and text you haven't sent goes out with them. An unsent / command still holds them.")
    }

    func testTheWordsHaveNoFullStop() {
        // docs/ui-v0.md §7 and user #1793: no 。 in the Settings pages.
        XCTAssertEqual(RoomSettings.SafeguardRewind.allCases.map(\.word), ["After Stop", "On Fallback"])
        for one in RoomSettings.SafeguardRewind.allCases { XCTAssertFalse(one.says.contains("。"), one.word) }
        XCTAssertFalse(QuietMentions.title.contains("。"))
        XCTAssertFalse(QuietMentions.says.contains("。"))
        for mode in RoomQuietOverride.allCases {
            XCTAssertFalse(mode.title.contains("。"))
            XCTAssertFalse(mode.says().contains("。"))
            XCTAssertFalse(mode.says(globalDefault: true).contains("。"))
            XCTAssertFalse(mode.says(globalDefault: false).contains("。"))
        }
    }
}
