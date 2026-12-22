import XCTest
@testable import AgentSwitchKit

/// Lead #4494: files on their way to Mac A when B is chosen go to neither; what had landed on A stays landed.
@MainActor
final class FileUploadsTests: XCTestCase {
    private let lan = APIEndpoint(host: "192.168.1.5", port: 4713, kind: .lan)
    private let turn = MacTurn()

    private nonisolated static func path(_ req: URLRequest) -> String {
        URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "path" }?.value ?? ""
    }

    private nonisolated static let lands: FakeTransport.Handler = { req, _ in
        (try JSONSerialization.data(withJSONObject: ["path": path(req), "name": MacPath.name(path(req)), "size": 1]), httpResponse(req.url))
    }

    private func mac(_ transport: FakeTransport) -> UploadTarget {
        UploadTarget(MacCall(AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: transport, token: "t"), turn: turn))
    }

    /// Each in a folder of its own, as the app copies them.
    private func files(_ names: String...) throws -> [URL] {
        try names.map {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appendingPathComponent($0)
            try Data("x".utf8).write(to: file)
            return file
        }
    }

    private func until(_ what: String, _ done: () -> Bool) async throws {
        for _ in 0..<500 where !done() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(done(), what)
    }

    func testAnotherMacChosenMidwayGetsNothingAndWhatLandedStays() async throws {
        let gate = Gate()
        let macA = FakeTransport { req, n in
            if n == 1 { await gate.wait() }               // the second hangs; it even lands on A, late
            return try await Self.lands(req, n)
        }
        let macB = FakeTransport(handler: Self.lands)
        let queue = FileUploads()
        var landed: [String] = [], held = 0
        queue.landed = { landed.append($0) }
        queue.began = { _ in held += 1; return { held -= 1 } }
        let picked = try files("1.jpg", "2.jpg", "3.jpg", "taken.jpg")
        let asking = queue.send(picked, to: "/a", taken: ["Taken.jpg"], on: mac(macA))
        XCTAssertEqual(asking.count, 1)
        try await until("the second is on its way") { macA.requests.count == 2 }
        XCTAssertEqual(landed, ["/a/1.jpg"])

        turn.next()                                       // B chosen
        XCTAssertEqual(queue.anotherMac(), 3, "one going, one waiting, one asked about")
        XCTAssertTrue(queue.uploads.isEmpty)
        XCTAssertTrue(picked.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) }, "no copy left on the phone")
        queue.answer(asking, .replace)                    // the question still open, answered on B

        // B's own go at once, not after A's hanging one.
        _ = queue.send(try files("b.jpg"), to: "/b", taken: [], on: mac(macB))
        try await until("B's own landed") { landed.contains("/b/b.jpg") }
        await gate.open()
        try await until("the time asked for is given back") { held == 0 }
        XCTAssertEqual(macA.requests.map(Self.path), ["/a/1.jpg", "/a/2.jpg"], "nothing more to A")
        XCTAssertEqual(macB.requests.map(Self.path), ["/b/b.jpg"], "and nothing of A's to B")
        XCTAssertEqual(landed, ["/a/1.jpg", "/b/b.jpg"], "A's late answer is not told on B")
    }

    /// Looked at before each, even where nobody said another was chosen; and photos still copied as it was.
    func testEachIsSentOnlyWhileItsMacIsTheOneInUse() async throws {
        let gate = Gate()
        let macA = FakeTransport { req, n in await gate.wait(); return try await Self.lands(req, n) }
        let queue = FileUploads(), a = mac(macA)
        _ = queue.send(try files("1.jpg", "2.jpg"), to: "/a", taken: [], on: a)
        try await until("the first is on its way") { macA.requests.count == 1 }
        turn.next()
        await gate.open()
        try await until("the first is done") { queue.uploads.count == 1 }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(macA.requests.count, 1, "the second is not sent")
        let late = try files("3.jpg")
        XCTAssertEqual(queue.send(late, to: "/a", taken: ["3.jpg"], on: a), [])
        XCTAssertEqual(queue.uploads.count, 1, "picked for A, copied after: not taken")
        XCTAssertFalse(FileManager.default.fileExists(atPath: late[0].path))
    }

    /// As before: one that failed waits for Retry and is not counted as stopped; `×` stops one, the next goes on.
    func testAFailedOneIsRetriedAndAStoppedOneLetGo() async throws {
        let macA = FakeTransport { req, n in
            if n == 0 { return (json(["error": "x"]), httpResponse(req.url, status: 500)) }
            if n == 1 { try await Task.sleep(for: .seconds(30)) }
            return try await Self.lands(req, n)
        }
        let queue = FileUploads()
        var landed: [String] = []
        queue.landed = { landed.append($0) }
        _ = queue.send(try files("1.jpg", "2.jpg", "3.jpg"), to: "/a", taken: [], on: mac(macA))
        try await until("the second is on its way") { macA.requests.count == 2 }
        queue.stop(queue.uploads[1].id)
        try await until("the third landed") { landed == ["/a/3.jpg"] }
        guard case .failed = queue.uploads.first?.state else { return XCTFail("the first says it failed") }
        queue.retry(queue.uploads[0].id)
        try await until("the first landed") { landed == ["/a/3.jpg", "/a/1.jpg"] }
        XCTAssertTrue(queue.uploads.isEmpty)
        XCTAssertEqual(queue.anotherMac(), 0)
    }

    private actor Gate {
        private var opened = false
        private var waiting: [CheckedContinuation<Void, Never>] = []
        func wait() async { if !opened { await withCheckedContinuation { waiting.append($0) } } }
        func open() { opened = true; waiting.forEach { $0.resume() }; waiting = [] }
    }
}
