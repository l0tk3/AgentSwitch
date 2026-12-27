import XCTest
@testable import AgentSwitchKit

/// The rooms' settings on the Mac (lead #2291): read, set, and none from a Mac before them.
final class RoomSettingsTests: XCTestCase {
    private let lan = APIEndpoint(host: "192.168.1.5", port: 4713, kind: .lan)

    func testReadSetAndAMacBefore() async throws {
        let replies: [(Int, String)] = [(200, #"{"safeguardRewind":"stop"}"#), (200, #"{"safeguardRewind":"fallback"}"#),
                                        (404, #"{"error":"room not found"}"#), (400, #"{"error":"bad"}"#)]
        let transport = FakeTransport { req, n in (Data(replies[n].1.utf8), httpResponse(req.url, status: replies[n].0)) }
        let api = AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: transport, token: "tok")
        let read = try await api.roomSettings()
        XCTAssertEqual(read, RoomSettings(safeguardRewind: .stop))
        let set = try await api.setSafeguardRewind(.fallback)
        XCTAssertEqual(set.safeguardRewind, .fallback)
        let before = try await api.roomSettings()
        XCTAssertNil(before, "a Mac before has none")
        do {
            _ = try await api.setSafeguardRewind(.stop)
            XCTFail("a 400 is an error")
        } catch {}
        XCTAssertEqual(transport.paths, ["/rooms/settings", "/rooms/settings", "/rooms/settings", "/rooms/settings"])
        XCTAssertEqual(transport.requests.map(\.httpMethod), ["GET", "PUT", "GET", "PUT"])
        XCTAssertEqual(transport.requests[1].httpBody.map { String(decoding: $0, as: UTF8.self) }, #"{"safeguardRewind":"fallback"}"#)
    }

    func testAWordNotKnownIsTheMacsDefault() throws {
        let later = try JSONDecoder().decode(RoomSettings.self, from: Data(#"{"safeguardRewind":"someday"}"#.utf8))
        XCTAssertEqual(later.safeguardRewind, .stop)
    }

    /// One-shot signal so an async test waits for a request to enter the transport instead of sleeping on a clock.
    private actor Signal {
        private var opened = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func fire() {
            opened = true
            let pending = waiters
            waiters.removeAll()
            pending.forEach { $0.resume() }
        }
        func wait() async {
            guard !opened else { return }
            await withCheckedContinuation { waiters.append($0) }
        }
    }

    /// Review #2333: a reading begun before a change, still on its way, is not shared with the one after it — that one
    /// goes out by itself and says what is there now.
    func testAReadingIsNotSharedWithOneBegunBefore() async throws {
        let state = LockedBox("stop")
        let gets = LockedBox(0)
        let shared = LockedBox(false)
        let firstIn = Signal(), secondIn = Signal(), letFirstGo = Signal(), letSecondGo = Signal()
        let transport = FakeTransport { req, _ in
            if req.httpMethod == "PUT" { state.withLock { $0 = "fallback" }; return (Data(#"{"safeguardRewind":"fallback"}"#.utf8), httpResponse(req.url)) }
            let now = state.value
            let getIndex = gets.withLock { $0 += 1; return $0 }
            if getIndex == 1 {
                await firstIn.fire()
                await letFirstGo.wait()
            } else {
                await secondIn.fire()
                await letSecondGo.wait()
            }
            return (Data(#"{"safeguardRewind":"\#(now)"}"#.utf8), httpResponse(req.url))
        }
        var built = AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: transport, token: "tok")
        built.coalescer = ReadCoalescer(joined: { _ in
            shared.withLock { $0 = true }
            Task {
                await secondIn.fire()
                await letFirstGo.fire()
                await letSecondGo.fire()
            }
        })
        let api = built
        async let before = api.roomSettings()
        await firstIn.wait()
        _ = try await api.setSafeguardRewind(.fallback)
        async let second = api.roomSettings()
        await secondIn.wait()
        await letFirstGo.fire()
        let first = try await before
        await letSecondGo.fire()
        let after = try await second
        XCTAssertFalse(shared.value)
        XCTAssertEqual(after?.safeguardRewind, .fallback)
        XCTAssertEqual(first?.safeguardRewind, .stop)
        XCTAssertEqual(transport.requests.filter { $0.httpMethod == "GET" }.count, 2)
    }

    /// Review #2335: read by itself, it is still tried again where the first did not get through, as every read is.
    func testAReadThatDidNotGetThroughIsTriedAgain() async throws {
        let transport = FakeTransport { req, n in
            if n == 0 { throw APIError.transport("timed out") }
            return (Data(#"{"safeguardRewind":"fallback"}"#.utf8), httpResponse(req.url))
        }
        let api = AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: transport, token: "tok")
        let read = try await api.roomSettings()
        XCTAssertEqual(read?.safeguardRewind, .fallback)
        XCTAssertEqual(transport.requests.count, 2)
    }

    /// Wait for Unsent Text (lead #4153): only its own field is sent, and a Mac before it has no such choice.
    func testWaitForUnsentText() async throws {
        let transport = FakeTransport { req, n in
            let reply = [#"{"safeguardRewind":"fallback","holdForDraft":true}"#, #"{"safeguardRewind":"fallback","holdForDraft":false}"#, #"{"safeguardRewind":"stop"}"#][n]
            return (Data(reply.utf8), httpResponse(req.url))
        }
        let api = AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: transport, token: "tok")
        let read = try await api.roomSettings()
        XCTAssertEqual(read, RoomSettings(safeguardRewind: .fallback, holdForDraft: true))
        let set = try await api.setHoldForDraft(false)
        XCTAssertEqual(set, RoomSettings(safeguardRewind: .fallback, holdForDraft: false))
        XCTAssertEqual(transport.requests[1].httpBody.map { String(decoding: $0, as: UTF8.self) }, #"{"holdForDraft":false}"#)
        let before = try await api.roomSettings()
        XCTAssertNotNil(before)
        XCTAssertNil(before?.holdForDraft)
    }

    /// It and Safeguard Rewind are changed one at a time; refused, it is as it was; on a Mac before it, nothing is sent.
    @MainActor func testWaitForUnsentTextIsOneChangeWithRewind() async {
        let turn = MacTurn(), holder = RoomSettingsHolder(turn: turn)
        await holder.load("A") { RoomSettings(holdForDraft: true) }
        let put = Gate<RoomSettings>()
        var rewinds = 0, failures = 0
        holder.setHoldForDraft(false, on: "A", write: { try await put.wait() }, failed: { _ in failures += 1 })
        await put.reached()
        XCTAssertEqual(holder.holdForDraft, false, "as picked, till it answers")
        XCTAssertTrue(holder.saving)
        XCTAssertNil(holder.setting)
        holder.set(.fallback, on: "A", write: { rewinds += 1; return RoomSettings(safeguardRewind: .fallback) })
        put.fail(Refused())
        while holder.saving { await Task.yield() }
        XCTAssertEqual(rewinds, 0)
        XCTAssertEqual(failures, 1)
        XCTAssertEqual(holder.holdForDraft, true, "as it was")
        XCTAssertNotNil(holder.problem)

        turn.next()
        await holder.load("B") { RoomSettings() }
        XCTAssertNil(holder.holdForDraft)
        var writes = 0
        holder.setHoldForDraft(false, on: "B", write: { writes += 1; return RoomSettings(holdForDraft: false) })
        XCTAssertFalse(holder.saving)
        XCTAssertEqual(writes, 0)
    }

    /// Reduce Interruptions (user #5424): decodes optional `quietMentions` (older Mac defaults to `false`) and sends only its own field on `PUT`.
    func testReduceInterruptions() async throws {
        let transport = FakeTransport { req, n in
            let reply = [
                #"{"safeguardRewind":"stop","holdForDraft":true,"quietMentions":true}"#,
                #"{"safeguardRewind":"stop","holdForDraft":true,"quietMentions":false}"#,
                #"{"safeguardRewind":"stop","holdForDraft":true}"#,
            ][n]
            return (Data(reply.utf8), httpResponse(req.url))
        }
        let api = AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: transport, token: "tok")
        let read = try await api.roomSettings()
        XCTAssertEqual(read, RoomSettings(safeguardRewind: .stop, holdForDraft: true, quietMentions: true))
        let set = try await api.setQuietMentions(false)
        XCTAssertEqual(set, RoomSettings(safeguardRewind: .stop, holdForDraft: true, quietMentions: false))
        XCTAssertEqual(transport.requests[1].httpBody.map { String(decoding: $0, as: UTF8.self) }, #"{"quietMentions":false}"#)
        // Older daemon without `quietMentions`: defaults to `false`.
        let older = try await api.roomSettings()
        XCTAssertEqual(older, RoomSettings(safeguardRewind: .stop, holdForDraft: true, quietMentions: false))
        XCTAssertEqual(older?.quietMentions, false)

        // #6044: Reduce Interruptions copy only allows key decisions or blockers (no direct-replies exception).
        let activeCopies = [
            RoomSettings.quietSays,
            RoomSettings.channelQuietSays(.inherit, global: true),
            RoomSettings.channelQuietSays(.on, global: false),
        ]
        for copy in activeCopies {
            XCTAssertTrue(copy.contains("key decisions or blockers"), copy)
            XCTAssertFalse(copy.lowercased().contains("direct replies"), copy)
        }
    }

    /// Reduce Interruptions shares the single in-flight slot on a Mac, rolls back on failure, and clears error on retry.
    @MainActor func testReduceInterruptionsIsOneChangeWithOtherSettings() async {
        let turn = MacTurn(), holder = RoomSettingsHolder(turn: turn)
        await holder.load("A") { RoomSettings(holdForDraft: true, quietMentions: false) }
        XCTAssertEqual(holder.quietMentions, false)
        let put = Gate<RoomSettings>()
        var rewinds = 0, holds = 0, failures = 0
        holder.setQuietMentions(true, on: "A", write: { try await put.wait() }, failed: { _ in failures += 1 })
        await put.reached()
        XCTAssertEqual(holder.quietMentions, true, "optimistic while saving")
        XCTAssertTrue(holder.saving)
        holder.set(.fallback, on: "A", write: { rewinds += 1; return RoomSettings(safeguardRewind: .fallback) })
        holder.setHoldForDraft(false, on: "A", write: { holds += 1; return RoomSettings(holdForDraft: false) })
        put.fail(Refused())
        while holder.saving { await Task.yield() }
        XCTAssertEqual(rewinds, 0)
        XCTAssertEqual(holds, 0)
        XCTAssertEqual(failures, 1)
        XCTAssertEqual(holder.quietMentions, false, "rolled back on error")
        XCTAssertNotNil(holder.problem)

        holder.setQuietMentions(true, on: "A", write: { RoomSettings(holdForDraft: true, quietMentions: true) })
        while holder.saving { await Task.yield() }
        XCTAssertEqual(holder.quietMentions, true)
        XCTAssertNil(holder.problem)
        XCTAssertTrue(holder.isShowing("A"))
        XCTAssertFalse(holder.isShowing("B"))
        turn.next()
        XCTAssertFalse(holder.isShowing("A"), "previous turn's settings do not bleed across Mac switch")
    }

    // MARK: - the holder (review #2329, #2330, #2331)

    private struct Refused: Error {}

    /// An answer held back till opened.
    @MainActor private final class Gate<T: Sendable> {
        private var waiting: CheckedContinuation<T, Error>?
        var isWaiting: Bool { waiting != nil }
        func wait() async throws -> T { try await withCheckedThrowingContinuation { waiting = $0 } }
        func open(_ value: T) { waiting?.resume(returning: value); waiting = nil }
        func fail(_ error: Error) { waiting?.resume(throwing: error); waiting = nil }
        func reached() async { while waiting == nil { await Task.yield() } }
    }

    /// To B and back to A while A's change is on its way: A's next turn waits for it and reads after it, and its
    /// failure — a turn before — goes nowhere (review #2329: a 401 then marked the new connection unauthorized).
    @MainActor func testAChangeOnItsWayIsWaitedForAndItsFailureIsNotTheNewTurns() async {
        let turn = MacTurn(), holder = RoomSettingsHolder(turn: turn)
        await holder.load("A") { RoomSettings(safeguardRewind: .stop) }
        let put = Gate<RoomSettings>()
        var failures = 0
        holder.set(.fallback, on: "A", write: { try await put.wait() }, failed: { _ in failures += 1 })
        XCTAssertEqual(holder.setting, .fallback)
        await put.reached()
        turn.next()
        holder.show("B")
        XCTAssertNil(holder.settings)
        XCTAssertNil(holder.setting, "B has none on its way")
        turn.next()
        var read = 0
        let reading = Task { await holder.load("A") { read += 1; return RoomSettings(safeguardRewind: .fallback) } }
        await Task.yield()
        XCTAssertEqual(holder.setting, .fallback, "A's change still on its way: nothing else to pick")
        XCTAssertEqual(read, 0, "read only once it lands")
        put.fail(Refused())
        await reading.value
        XCTAssertEqual(failures, 0, "a turn before: not said")
        XCTAssertNil(holder.problem)
        XCTAssertEqual(read, 1)
        XCTAssertEqual(holder.settings?.safeguardRewind, .fallback)
    }

    /// A reading of A from before going to B and back comes after this turn's: not taken.
    @MainActor func testAReadingFromATurnBeforeIsNotTaken() async {
        let turn = MacTurn(), holder = RoomSettingsHolder(turn: turn)
        let slow = Gate<RoomSettings?>()
        let first = Task { await holder.load("A") { try await slow.wait() } }
        await slow.reached()
        turn.next()
        holder.show("B")
        turn.next()
        await holder.load("A") { RoomSettings(safeguardRewind: .fallback) }
        slow.open(RoomSettings(safeguardRewind: .stop))
        await first.value
        XCTAssertEqual(holder.settings?.safeguardRewind, .fallback)
    }

    /// Review #2330: a Mac that had none (404), then fails otherwise (503): said, not hidden; then read: as it is.
    @MainActor func testOnlyA404Hides() async {
        let holder = RoomSettingsHolder(turn: MacTurn())
        await holder.load("A") { nil }
        XCTAssertTrue(holder.unsupported)
        await holder.load("A") { throw Refused() }
        XCTAssertFalse(holder.unsupported)
        XCTAssertNotNil(holder.problem)
        XCTAssertNil(holder.settings)
        await holder.load("A") { RoomSettings() }
        XCTAssertNil(holder.problem)
        XCTAssertEqual(holder.settings, RoomSettings())
    }

    /// One change at a time on a Mac; one that failed is said, and the next that works clears it.
    @MainActor func testOneChangeAtATime() async {
        let holder = RoomSettingsHolder(turn: MacTurn())
        await holder.load("A") { RoomSettings() }
        let put = Gate<RoomSettings>()
        var writes = 0, failures = 0
        holder.set(.fallback, on: "A", write: { writes += 1; return try await put.wait() }, failed: { _ in failures += 1 })
        holder.set(.fallback, on: "A", write: { writes += 1; return RoomSettings(safeguardRewind: .fallback) })
        await put.reached()
        XCTAssertEqual(writes, 1)
        put.fail(Refused())
        while holder.setting != nil { await Task.yield() }
        XCTAssertEqual(failures, 1)
        XCTAssertNotNil(holder.problem)
        XCTAssertEqual(holder.settings?.safeguardRewind, .stop, "as it was")
        holder.set(.fallback, on: "A", write: { RoomSettings(safeguardRewind: .fallback) })
        while holder.setting != nil { await Task.yield() }
        XCTAssertEqual(holder.settings?.safeguardRewind, .fallback)
        XCTAssertNil(holder.problem)
    }
}
