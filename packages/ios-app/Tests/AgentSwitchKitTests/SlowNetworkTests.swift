import XCTest
@testable import AgentSwitchKit

/// docs/app-v0.md §5 慢网络 (user #804): a page's first read kept for the next start, reads asked twice sharing one
/// request, waits that grow on a slow path.
final class SlowNetworkTests: XCTestCase {
    private let lan = APIEndpoint(host: "192.168.1.5", port: 4713, kind: .lan)

    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testWhatIsKept() {
        XCTAssertTrue(ResponseCache.keeps(["terminals"], query: []))
        XCTAssertTrue(ResponseCache.keeps(["sessions"], query: [URLQueryItem(name: "limit", value: "100")]))
        XCTAssertTrue(ResponseCache.keeps(["rooms"], query: []))
        XCTAssertTrue(ResponseCache.keeps(["rooms", "a1b2c3d4e5"], query: []))
        XCTAssertTrue(ResponseCache.keeps(["sessions", "codex", "s1", "record"], query: [URLQueryItem(name: "limit", value: "60")]))
        XCTAssertFalse(ResponseCache.keeps(["sessions", "codex", "s1", "record"], query: [URLQueryItem(name: "before", value: "9")]), "a later page")
        XCTAssertFalse(ResponseCache.keeps(["rooms", "attention"], query: []))
        XCTAssertFalse(ResponseCache.keeps(["sessions", "search"], query: [URLQueryItem(name: "q", value: "x")]))
        XCTAssertFalse(ResponseCache.keeps(["me"], query: []))
    }

    func testAFirstReadIsKeptAndReadBack() async throws {
        let transport = FakeTransport { req, _ in (Data(#"{"terminals":[],"agents":["codex"]}"#.utf8), httpResponse(req.url)) }
        var api = AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: transport, token: "t")
        api.cache = ResponseCache(folder: try folder())
        XCTAssertNil(api.cached(["terminals"], as: TerminalList.self))
        _ = try await api.terminals()
        let kept = try XCTUnwrap(api.cached(["terminals"], as: TerminalList.self))
        XCTAssertEqual(kept.value.agents, ["codex"])
        XCTAssertLessThan(Date().timeIntervalSince(kept.at), 60)
        api.cache?.clear()
        XCTAssertNil(api.cached(["terminals"], as: TerminalList.self))
    }

    func testAnErrorIsNotKept() async throws {
        let transport = FakeTransport { req, _ in (Data(#"{"error":"no"}"#.utf8), httpResponse(req.url, status: 500)) }
        var api = AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: transport, token: "t")
        api.cache = ResponseCache(folder: try folder())
        _ = try? await api.terminals()
        XCTAssertNil(api.cache?.load(["terminals"]))
    }

    func testTheSameReadAskedTwiceGoesOutOnce() async throws {
        let transport = FakeTransport { req, _ in
            try await Task.sleep(for: .milliseconds(150))
            return (Data(#"{"terminals":[],"agents":[]}"#.utf8), httpResponse(req.url))
        }
        var built = AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: transport, token: "t")
        built.coalescer = ReadCoalescer()
        let api = built
        async let a = api.terminals()
        async let b = api.terminals()
        _ = try await (a, b)
        XCTAssertEqual(transport.paths.filter { $0 == "/terminals" }.count, 1)
        _ = try await api.terminals()
        XCTAssertEqual(transport.paths.filter { $0 == "/terminals" }.count, 2, "one that comes after goes out again")
    }

    func testARequestWaitsAsLongAsThePathNeeds() async throws {
        actor SlowPath: EndpointProviding {
            let e: APIEndpoint
            init(_ e: APIEndpoint) { self.e = e }
            func endpoint() async throws -> APIEndpoint { e }
            func reportFailure(_ endpoint: APIEndpoint) async {}
            func timeout(_ base: TimeInterval) async -> TimeInterval { base * 2 }
        }
        let transport = FakeTransport { req, _ in (Data(#"{"terminals":[],"agents":[]}"#.utf8), httpResponse(req.url)) }
        let api = AgentSwitchAPI(endpoints: SlowPath(lan), transport: transport, token: "t")
        _ = try await api.terminals()
        XCTAssertEqual(transport.requests.first?.timeoutInterval, 30)
    }
}
