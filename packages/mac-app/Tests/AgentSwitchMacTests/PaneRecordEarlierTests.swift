@testable import AgentSwitchMac
import AgentSwitchMacCore
import Foundation
import XCTest

/// Regression tests for `#8141` / `#8154` / `#8156`:
/// `PaneRecord.earlier()` and `SubagentViewerState.loadEarlier()` late-response races after tail replacement,
/// rewind, session switch, and ABA same-cursor reuse.
@MainActor
final class PaneRecordEarlierTests: XCTestCase {
    private actor RecordRaceTransport: HTTPTransport {
        struct PendingGate {
            let continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>
            let url: URL
        }

        private var tailResponses: [String: Data] = [:]
        private var earlierResponses: [String: Data] = [:]
        private var subagentTailResponses: [String: (Data, String)] = [:]
        private var subagentEarlierResponses: [String: Data] = [:]
        private var heldGates: [String: [PendingGate]] = [:]
        private var holdCounts: [String: Int] = [:]
        private var failNextEarlierKeys: Set<String> = []
        private var tailHits = 0

        func tailRequestCount() -> Int { tailHits }

        func setTail(session: String, items: Range<Int>, cursor: Int64, more: Bool, prefix: String = "msg", lastItemText: String? = nil) {
            tailResponses[session] = Self.encodeRecord(session: session, items: items, cursor: cursor, more: more, prefix: prefix, lastItemText: lastItemText)
        }

        func setEarlier(session: String, before: Int64, items: Range<Int>, cursor: Int64, more: Bool, prefix: String = "msg") {
            earlierResponses["\(session):\(before)"] = Self.encodeRecord(session: session, items: items, cursor: cursor, more: more, prefix: prefix)
        }

        func setSubagentTail(subId: String, status: String = "running", items: Range<Int>, cursor: Int64, more: Bool, etag: String, prefix: String = "sub", lastItemText: String? = nil) {
            subagentTailResponses[subId] = (Self.encodeSubagentRecord(subId: subId, status: status, items: items, cursor: cursor, more: more, prefix: prefix, lastItemText: lastItemText), etag)
        }

        func setSubagentEarlier(subId: String, before: Int64, items: Range<Int>, cursor: Int64, more: Bool, prefix: String = "sub") {
            subagentEarlierResponses["sub:\(subId):\(before)"] = Self.encodeSubagentRecord(subId: subId, status: "running", items: items, cursor: cursor, more: more, prefix: prefix)
        }

        func holdEarlier(key: String, count: Int = 1) {
            holdCounts[key, default: 0] += count
        }

        func holdEarlier(session: String, before: Int64, count: Int = 1) {
            holdEarlier(key: "\(session):\(before)", count: count)
        }

        func holdSubagentEarlier(subId: String, before: Int64, count: Int = 1) {
            holdEarlier(key: "sub:\(subId):\(before)", count: count)
        }

        func failNextEarlier(session: String, before: Int64) {
            failNextEarlierKeys.insert("\(session):\(before)")
        }

        func waitHeld(key: String, count: Int = 1) async throws {
            for _ in 0..<500 {
                if (heldGates[key]?.count ?? 0) >= count { return }
                try await Task.sleep(for: .milliseconds(2))
            }
            throw URLError(.timedOut)
        }

        func waitHeld(session: String, before: Int64, count: Int = 1) async throws {
            try await waitHeld(key: "\(session):\(before)", count: count)
        }

        func waitSubagentHeld(subId: String, before: Int64, count: Int = 1) async throws {
            try await waitHeld(key: "sub:\(subId):\(before)", count: count)
        }

        /// Resumes the oldest held request for `key` with either an override payload, stored response, or an error,
        /// even if the caller's Task was cancelled (verifying `pageEpoch` + `cursor` + `earlierToken` guards).
        func releaseFirstHeld(key: String, payload: Data? = nil, error: Error? = nil) {
            guard var list = heldGates[key], !list.isEmpty else { return }
            let gate = list.removeFirst()
            heldGates[key] = list.isEmpty ? nil : list
            if let error {
                gate.continuation.resume(throwing: error)
                return
            }
            let data = payload
                ?? (key.hasPrefix("sub:") ? subagentEarlierResponses[key] : earlierResponses[key])
                ?? Data("{}".utf8)
            let resp = HTTPURLResponse(url: gate.url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            gate.continuation.resume(returning: (data, resp))
        }

        func releaseEarlier(session: String, before: Int64, items: Range<Int>? = nil, cursor: Int64? = nil, more: Bool? = nil, prefix: String = "msg", error: Error? = nil) {
            let overrideData: Data? = if let items, let cursor, let more {
                Self.encodeRecord(session: session, items: items, cursor: cursor, more: more, prefix: prefix)
            } else {
                nil
            }
            releaseFirstHeld(key: "\(session):\(before)", payload: overrideData, error: error)
        }

        func releaseSubagentEarlier(subId: String, before: Int64, items: Range<Int>? = nil, cursor: Int64? = nil, more: Bool? = nil, prefix: String = "sub", error: Error? = nil) {
            let overrideData: Data? = if let items, let cursor, let more {
                Self.encodeSubagentRecord(subId: subId, status: "running", items: items, cursor: cursor, more: more, prefix: prefix)
            } else {
                nil
            }
            releaseFirstHeld(key: "sub:\(subId):\(before)", payload: overrideData, error: error)
        }

        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let url = request.url!
            let path = url.path
            let parts = path.split(separator: "/")
            let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let before = comps?.queryItems?.first(where: { $0.name == "before" })?.value.flatMap(Int64.init)

            // /sessions/:harness/:id/subagents/:subId/record
            if parts.count >= 6, parts[3] == "subagents", parts[5] == "record" {
                let subId = String(parts[4])
                if let before {
                    let key = "sub:\(subId):\(before)"
                    if let remaining = holdCounts[key], remaining > 0 {
                        holdCounts[key] = remaining - 1
                        return try await withCheckedThrowingContinuation { cont in
                            heldGates[key, default: []].append(PendingGate(continuation: cont, url: url))
                        }
                    }
                    let data = subagentEarlierResponses[key] ?? Self.encodeSubagentRecord(subId: subId, status: "running", items: 0..<0, cursor: 0, more: false, prefix: "sub")
                    return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!)
                }
                if let (data, etag) = subagentTailResponses[subId] {
                    if request.value(forHTTPHeaderField: "If-None-Match") == etag {
                        return (Data(), HTTPURLResponse(url: url, statusCode: 304, httpVersion: nil, headerFields: ["ETag": etag])!)
                    }
                    return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json", "ETag": etag])!)
                }
                return (Data(#"{"error":"not_found"}"#.utf8), HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!)
            }

            if path.hasSuffix("/subagents") {
                return (Data(#"{"subagents":[]}"#.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }

            // /sessions/:harness/:id/record
            let session = parts.count >= 4 ? String(parts[2]) : ""
            if let before {
                let key = "\(session):\(before)"
                if failNextEarlierKeys.remove(key) != nil {
                    throw URLError(.timedOut)
                }
                if let remaining = holdCounts[key], remaining > 0 {
                    holdCounts[key] = remaining - 1
                    return try await withCheckedThrowingContinuation { cont in
                        heldGates[key, default: []].append(PendingGate(continuation: cont, url: url))
                    }
                }
                let data = earlierResponses[key] ?? Self.encodeRecord(session: session, items: 0..<0, cursor: 0, more: false, prefix: "msg")
                return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!)
            }

            tailHits += 1
            let data = tailResponses[session] ?? Self.encodeRecord(session: session, items: 0..<0, cursor: 0, more: false, prefix: "msg")
            return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!)
        }

        private static func encodeItems(_ items: Range<Int>, prefix: String, lastItemText: String? = nil) -> [[String: Any]] {
            let lastIdx = items.last
            return items.map { idx in
                [
                    "id": "\(idx)",
                    "type": idx % 2 == 0 ? "user" : "answer",
                    "ts": Double(1_700_000_000_000 + idx * 1000),
                    "text": (idx == lastIdx ? lastItemText : nil) ?? "\(prefix)-\(idx)"
                ]
            }
        }

        private static func encodeRecord(session: String, items: Range<Int>, cursor: Int64, more: Bool, prefix: String, lastItemText: String? = nil) -> Data {
            let payload: [String: Any] = [
                "session": [
                    "harness": "codex",
                    "id": session,
                    "cwd": "/tmp/demo",
                    "title": "Test session",
                    "updatedAt": Double(1_700_000_000_000)
                ],
                "items": encodeItems(items, prefix: prefix, lastItemText: lastItemText),
                "plan": [],
                "cursor": cursor,
                "more": more,
                "rev": "rev-\(cursor)-\(items.count)"
            ]
            return try! JSONSerialization.data(withJSONObject: payload)
        }

        private static func encodeSubagentRecord(subId: String, status: String, items: Range<Int>, cursor: Int64, more: Bool, prefix: String, lastItemText: String? = nil) -> Data {
            let payload: [String: Any] = [
                "subagent": [
                    "id": subId,
                    "parentId": "s1",
                    "name": "Worker",
                    "type": "general",
                    "status": status,
                    "startedAt": Double(1_700_000_000_000),
                    "updatedAt": Double(1_700_000_010_000)
                ],
                "items": encodeItems(items, prefix: prefix, lastItemText: lastItemText),
                "plan": [],
                "cursor": cursor,
                "more": more,
                "rev": "subrev-\(cursor)-\(items.count)"
            ]
            return try! JSONSerialization.data(withJSONObject: payload)
        }
    }

    private func waitUntil(timeout: Duration = .seconds(2), _ predicate: @escaping @MainActor () -> Bool) async throws {
        let start = ContinuousClock.now
        while ContinuousClock.now - start < timeout {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Timed out waiting for condition")
    }

    /// Core `#8141` race: 200 items -> `earlier(before: 140)` in flight -> tail shrinks to 20 first (`replaced = true`, `more = false`)
    /// -> late `earlier(before: 140)` arrives second -> MUST discard stale items, keep 20 items, `more == false`, `loadingEarlier == false`.
    func testLateEarlierAfterTailShrinkDoesNotResurrectItemsOrFlipMore() async throws {
        let transport = RecordRaceTransport()
        await transport.setTail(session: "s1", items: 140..<200, cursor: 140, more: true)
        await transport.setEarlier(session: "s1", before: 140, items: 60..<140, cursor: 60, more: true)
        await transport.holdEarlier(session: "s1", before: 140)

        let client = DaemonClient(port: 4711, transport: transport)
        let record = PaneRecord()
        defer { record.stop() }

        record.followReadOnly(harness: "codex", session: "s1", client: { client })
        try await waitUntil { record.loaded && record.items.count == 60 }
        XCTAssertTrue(record.more)
        XCTAssertEqual(record.items.first?.id, "140")
        XCTAssertEqual(record.items.last?.id, "199")

        // Start earlier(before: 140) and hold it in flight.
        record.earlier()
        XCTAssertTrue(record.loadingEarlier)
        try await transport.waitHeld(session: "s1", before: 140)

        // Tail replacement (e.g. /rewind from 200 -> 20 items) arrives FIRST.
        await transport.setTail(session: "s1", items: 0..<20, cursor: 0, more: false)
        record.refresh()
        try await waitUntil { record.items.count == 20 }
        XCTAssertFalse(record.more)
        XCTAssertFalse(record.loadingEarlier)
        XCTAssertEqual(record.items.map(\.id), (0..<20).map(String.init))

        // Late earlier(before: 140) arrives SECOND -> must be dropped completely.
        await transport.releaseEarlier(session: "s1", before: 140)
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(record.items.map(\.id), (0..<20).map(String.init))
        XCTAssertFalse(record.more)
        XCTAssertFalse(record.loadingEarlier)
    }

    /// Reverse-order normal control: 200 items -> `earlier(before: 140)` arrives FIRST -> tail shrinks to 20 arrives SECOND.
    func testReverseOrderEarlierBeforeTailShrinkAppliesNormallyThenShrinksCleanly() async throws {
        let transport = RecordRaceTransport()
        await transport.setTail(session: "s1", items: 140..<200, cursor: 140, more: true)
        await transport.setEarlier(session: "s1", before: 140, items: 60..<140, cursor: 60, more: true)

        let client = DaemonClient(port: 4711, transport: transport)
        let record = PaneRecord()
        defer { record.stop() }

        record.followReadOnly(harness: "codex", session: "s1", client: { client })
        try await waitUntil { record.loaded && record.items.count == 60 }

        // earlier(before: 140) completes first in normal order.
        record.earlier()
        try await waitUntil { !record.loadingEarlier && record.items.count == 140 }
        XCTAssertEqual(record.items.first?.id, "60")
        XCTAssertEqual(record.items.last?.id, "199")
        XCTAssertTrue(record.more)

        // Then tail shrink to 20 arrives and replaces the timeline cleanly.
        await transport.setTail(session: "s1", items: 0..<20, cursor: 0, more: false)
        record.refresh()
        try await waitUntil { record.items.count == 20 }
        XCTAssertEqual(record.items.map(\.id), (0..<20).map(String.init))
        XCTAssertFalse(record.more)
        XCTAssertFalse(record.loadingEarlier)
    }

    /// Normal pagination must still succeed when an identical no-op tail poll or incremental tail growth (`replaced == false`)
    /// arrives while `earlier()` is in flight (`#8154`).
    func testEarlierSucceedsAcrossNoOpPollAndIncrementalTailGrowth() async throws {
        let transport = RecordRaceTransport()
        await transport.setTail(session: "s1", items: 140..<200, cursor: 140, more: true)
        await transport.setEarlier(session: "s1", before: 140, items: 60..<140, cursor: 60, more: true)
        await transport.holdEarlier(session: "s1", before: 140)

        let client = DaemonClient(port: 4711, transport: transport)
        let record = PaneRecord()
        defer { record.stop() }

        record.followReadOnly(harness: "codex", session: "s1", client: { client })
        try await waitUntil { record.loaded && record.items.count == 60 }

        record.earlier()
        XCTAssertTrue(record.loadingEarlier)
        try await transport.waitHeld(session: "s1", before: 140)

        // 1) Identical no-op tail poll arrives while earlier() is in flight.
        let hitsBeforeNoOp = await transport.tailRequestCount()
        record.refresh()
        for _ in 0..<200 {
            if await transport.tailRequestCount() > hitsBeforeNoOp { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(15))
        XCTAssertTrue(record.loadingEarlier)

        // 2) Incremental tail growth (141..<201, overlaps held 140..<200 -> replaced == false).
        await transport.setTail(session: "s1", items: 141..<201, cursor: 141, more: true)
        record.refresh()
        try await waitUntil { record.items.count == 61 }
        XCTAssertTrue(record.loadingEarlier)
        XCTAssertEqual(record.items.last?.id, "200")

        // 3) In-flight earlier(before: 140) now returns and prepends cleanly.
        await transport.releaseEarlier(session: "s1", before: 140)
        try await waitUntil { !record.loadingEarlier && record.items.count == 141 }
        XCTAssertEqual(record.items.first?.id, "60")
        XCTAssertEqual(record.items.last?.id, "200")
        XCTAssertTrue(record.more)
    }

    /// `#8156` ABA same-cursor test (both stale success AND stale error):
    /// old `earlier(C)` held -> tail shrinks to 20 -> session grows back so cursor is `C` again -> new `earlier(C)` held
    /// -> old `earlier(C)` returning success or error MUST NOT mutate `items`/`more`/`cursor`/`error` or clear `loadingEarlier`
    /// -> new `earlier(C)` resolves and merges exactly once.
    func testABASameCursorOldSuccessAndOldErrorDoNotCorruptNewEarlier() async throws {
        for oldFails in [false, true] {
            let transport = RecordRaceTransport()
            let c: Int64 = 140
            await transport.setTail(session: "s1", items: 140..<200, cursor: c, more: true, prefix: "gen1")
            await transport.holdEarlier(session: "s1", before: c, count: 2)

            let client = DaemonClient(port: 4711, transport: transport)
            let record = PaneRecord()
            defer { record.stop() }

            record.followReadOnly(harness: "codex", session: "s1", client: { client })
            try await waitUntil { record.loaded && record.items.count == 60 }

            // 1) Old earlier(C) held in flight.
            record.earlier()
            XCTAssertTrue(record.loadingEarlier)
            try await transport.waitHeld(session: "s1", before: c, count: 1)

            // 2) Full tail replacement shrinks to 20 items (`more == false`).
            await transport.setTail(session: "s1", items: 0..<20, cursor: 0, more: false, prefix: "rewound")
            record.refresh()
            try await waitUntil { record.items.count == 20 && !record.more }
            XCTAssertFalse(record.loadingEarlier)

            // 3) Session continues writing until cursor returns to exact same value C (`140..<200`, `cursor == 140`).
            await transport.setTail(session: "s1", items: 140..<200, cursor: c, more: true, prefix: "gen2")
            record.refresh()
            try await waitUntil { record.items.count == 60 && record.items.first?.text == "gen2-140" }
            XCTAssertTrue(record.more)

            // Set an unrelated dock error banner to verify stale earlier() never clears or overwrites `error`.
            record.setError("existing-banner")

            // 4) New earlier(C) held in flight alongside stale earlier(C).
            record.earlier()
            XCTAssertTrue(record.loadingEarlier)
            try await transport.waitHeld(session: "s1", before: c, count: 2)

            // 5) Old earlier(C) completes (success with stale gen1 payload OR network error).
            if oldFails {
                await transport.releaseEarlier(session: "s1", before: c, error: URLError(.networkConnectionLost))
            } else {
                await transport.releaseEarlier(session: "s1", before: c, items: 60..<140, cursor: 60, more: false, prefix: "stale-gen1")
            }
            try await Task.sleep(for: .milliseconds(35))

            // Must NOT mutate items, more, error, or prematurely clear new request's loadingEarlier.
            XCTAssertTrue(record.loadingEarlier, "stale earlier(C) (oldFails=\(oldFails)) must not clear active loadingEarlier")
            XCTAssertEqual(record.items.count, 60)
            XCTAssertEqual(record.items.first?.text, "gen2-140")
            XCTAssertTrue(record.more)
            XCTAssertEqual(record.error, "existing-banner")

            // 6) New earlier(C) resolves -> merges gen2 earlier items exactly once and clears loadingEarlier.
            await transport.releaseEarlier(session: "s1", before: c, items: 60..<140, cursor: 60, more: true, prefix: "gen2-old")
            try await waitUntil { !record.loadingEarlier && record.items.count == 140 }
            XCTAssertEqual(record.items.first?.id, "60")
            XCTAssertEqual(record.items.first?.text, "gen2-old-60")
            XCTAssertEqual(record.items[80].text, "gen2-140")
            XCTAssertTrue(record.more)
            XCTAssertEqual(record.error, "existing-banner")
            XCTAssertFalse(record.items.contains { $0.text.hasPrefix("stale-gen1") })
        }
    }

    /// Session switch and error recovery: switching session invalidates stale `earlier()`, and a failed `earlier()` resets `loadingEarlier`.
    func testSessionSwitchInvalidatesEarlierAndErrorResetsLoadingEarlier() async throws {
        let transport = RecordRaceTransport()
        await transport.setTail(session: "s1", items: 140..<200, cursor: 140, more: true)
        await transport.setEarlier(session: "s1", before: 140, items: 60..<140, cursor: 60, more: true)
        await transport.holdEarlier(session: "s1", before: 140)

        await transport.setTail(session: "s2", items: 100..<160, cursor: 100, more: true)
        await transport.setEarlier(session: "s2", before: 100, items: 20..<100, cursor: 20, more: true)
        await transport.failNextEarlier(session: "s2", before: 100)

        let client = DaemonClient(port: 4711, transport: transport)
        let record = PaneRecord()
        defer { record.stop() }

        record.followReadOnly(harness: "codex", session: "s1", client: { client })
        try await waitUntil { record.loaded && record.items.count == 60 }
        record.earlier()
        try await transport.waitHeld(session: "s1", before: 140)

        // Switch to s2 while s1's earlier() is still in flight.
        record.followReadOnly(harness: "codex", session: "s2", client: { client })
        try await waitUntil { record.loaded && record.items.first?.id == "100" }
        XCTAssertFalse(record.loadingEarlier)

        // Release s1's stale earlier() -> must be dropped.
        await transport.releaseEarlier(session: "s1", before: 140)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(record.items.first?.id, "100")
        XCTAssertEqual(record.items.last?.id, "159")

        // First earlier() on s2 fails with timeout -> loadingEarlier recovers to false, retry succeeds.
        record.earlier()
        try await waitUntil { !record.loadingEarlier }
        XCTAssertEqual(record.items.count, 60)

        record.earlier()
        try await waitUntil { !record.loadingEarlier && record.items.count == 140 }
        XCTAssertEqual(record.items.first?.id, "20")
        XCTAssertEqual(record.items.last?.id, "159")
    }

    /// `#8154`: `SubagentViewerState.loadEarlier()` shares the same `pageEpoch` + `earlierToken` + `cursor` defense
    /// against tail replacement and ABA same-cursor reuse.
    func testSubagentViewerStateLateEarlierAfterTailReplaceAndABASameCursor() async throws {
        let transport = RecordRaceTransport()
        let c: Int64 = 140
        await transport.setSubagentTail(subId: "sub-1", status: "running", items: 140..<200, cursor: c, more: true, etag: "\"e1\"", prefix: "sgen1")
        await transport.holdSubagentEarlier(subId: "sub-1", before: c, count: 2)

        let client = DaemonClient(port: 4711, transport: transport)
        let viewer = SubagentViewerState()
        viewer.pollInterval = .milliseconds(25)
        defer { viewer.stop() }

        viewer.select("sub-1", harness: "codex", sessionId: "s1", client: { client })
        try await waitUntil { !viewer.loading && viewer.items.count == 60 }
        XCTAssertTrue(viewer.more)

        // 1) Old loadEarlier(C) held in flight.
        viewer.loadEarlier(harness: "codex", sessionId: "s1", client: { client })
        XCTAssertTrue(viewer.loadingEarlier)
        try await transport.waitSubagentHeld(subId: "sub-1", before: c, count: 1)

        // 2) Poll receives tail replacement shrinking to 20 items (`more == false`).
        await transport.setSubagentTail(subId: "sub-1", status: "running", items: 0..<20, cursor: 0, more: false, etag: "\"e2\"", prefix: "srewound")
        try await waitUntil { viewer.items.count == 20 && !viewer.more }
        XCTAssertFalse(viewer.loadingEarlier)

        // 3) Subagent grows back to cursor C (`140..<200`, `cursor == 140`), new loadEarlier(C) held.
        await transport.setSubagentTail(subId: "sub-1", status: "running", items: 140..<200, cursor: c, more: true, etag: "\"e3\"", prefix: "sgen2")
        try await waitUntil { viewer.items.count == 60 && viewer.items.first?.text == "sgen2-140" }

        viewer.loadEarlier(harness: "codex", sessionId: "s1", client: { client })
        XCTAssertTrue(viewer.loadingEarlier)
        try await transport.waitSubagentHeld(subId: "sub-1", before: c, count: 2)

        // 4) Stale loadEarlier(C) resolves with stale sgen1 items -> dropped, loadingEarlier stays true.
        await transport.releaseSubagentEarlier(subId: "sub-1", before: c, items: 60..<140, cursor: 60, more: false, prefix: "stale-sgen1")
        try await Task.sleep(for: .milliseconds(35))
        XCTAssertTrue(viewer.loadingEarlier)
        XCTAssertEqual(viewer.items.count, 60)
        XCTAssertEqual(viewer.items.first?.text, "sgen2-140")
        XCTAssertTrue(viewer.more)

        // 5) New loadEarlier(C) resolves -> merges sgen2-old items once and clears loadingEarlier.
        await transport.releaseSubagentEarlier(subId: "sub-1", before: c, items: 60..<140, cursor: 60, more: true, prefix: "sgen2-old")
        try await waitUntil { !viewer.loadingEarlier && viewer.items.count == 140 }
        XCTAssertEqual(viewer.items.first?.id, "60")
        XCTAssertEqual(viewer.items.first?.text, "sgen2-old-60")
        XCTAssertFalse(viewer.items.contains { $0.text.hasPrefix("stale-sgen1") })
        XCTAssertEqual(viewer.cursor, 60)
        XCTAssertTrue(viewer.more)
    }

    /// `#8178` / `#8168`: While the first `earlier(140)` is in flight (`earliest == first == 140`, `cursor == 140`, `more == true`),
    /// an active session updating the latest item in place (`140..<200'`, same first offset/id/at/kind, same cursor/more)
    /// must NOT cancel or discard the in-flight `earlier(140)` in either `PaneRecord` or `SubagentViewerState`.
    func testFirstEarlierSurvivesInPlaceTailItemUpdateInPaneRecordAndSubagentViewer() async throws {
        // 1) PaneRecord
        do {
            let transport = RecordRaceTransport()
            await transport.setTail(session: "s1", items: 140..<200, cursor: 140, more: true, lastItemText: "step-1")
            await transport.setEarlier(session: "s1", before: 140, items: 60..<140, cursor: 60, more: true)
            await transport.holdEarlier(session: "s1", before: 140)

            let client = DaemonClient(port: 4711, transport: transport)
            let record = PaneRecord()
            defer { record.stop() }

            record.followReadOnly(harness: "codex", session: "s1", client: { client })
            try await waitUntil { record.loaded && record.items.count == 60 }
            XCTAssertEqual(record.items.last?.text, "step-1")

            record.earlier()
            XCTAssertTrue(record.loadingEarlier)
            try await transport.waitHeld(session: "s1", before: 140)

            // Active turn mutates tail item 199 in place while first earlier(140) is in flight.
            await transport.setTail(session: "s1", items: 140..<200, cursor: 140, more: true, lastItemText: "step-2-updated")
            record.refresh()
            try await waitUntil { record.items.last?.text == "step-2-updated" }
            XCTAssertTrue(record.loadingEarlier, "in-place tail update must not cancel in-flight first earlier()")

            await transport.releaseEarlier(session: "s1", before: 140)
            try await waitUntil { !record.loadingEarlier && record.items.count == 140 }
            XCTAssertEqual(record.items.first?.id, "60")
            XCTAssertEqual(record.items.last?.text, "step-2-updated")
            XCTAssertTrue(record.more)
        }

        // 2) SubagentViewerState
        do {
            let transport = RecordRaceTransport()
            await transport.setSubagentTail(subId: "sub-1", status: "running", items: 140..<200, cursor: 140, more: true, etag: "\"v1\"", lastItemText: "sub-step-1")
            await transport.setSubagentEarlier(subId: "sub-1", before: 140, items: 60..<140, cursor: 60, more: true)
            await transport.holdSubagentEarlier(subId: "sub-1", before: 140)

            let client = DaemonClient(port: 4711, transport: transport)
            let viewer = SubagentViewerState()
            viewer.pollInterval = .milliseconds(25)
            defer { viewer.stop() }

            viewer.select("sub-1", harness: "codex", sessionId: "s1", client: { client })
            try await waitUntil { !viewer.loading && viewer.items.count == 60 }
            XCTAssertEqual(viewer.items.last?.text, "sub-step-1")

            viewer.loadEarlier(harness: "codex", sessionId: "s1", client: { client })
            XCTAssertTrue(viewer.loadingEarlier)
            try await transport.waitSubagentHeld(subId: "sub-1", before: 140)

            // Active subagent mutates tail item 199 in place while first loadEarlier(140) is in flight.
            await transport.setSubagentTail(subId: "sub-1", status: "running", items: 140..<200, cursor: 140, more: true, etag: "\"v2\"", lastItemText: "sub-step-2-updated")
            try await waitUntil { viewer.items.last?.text == "sub-step-2-updated" }
            XCTAssertTrue(viewer.loadingEarlier, "in-place subagent tail update must not cancel in-flight first loadEarlier()")

            await transport.releaseSubagentEarlier(subId: "sub-1", before: 140)
            try await waitUntil { !viewer.loadingEarlier && viewer.items.count == 140 }
            XCTAssertEqual(viewer.items.first?.id, "60")
            XCTAssertEqual(viewer.items.last?.text, "sub-step-2-updated")
            XCTAssertEqual(viewer.cursor, 60)
            XCTAssertTrue(viewer.more)
        }
    }
}
