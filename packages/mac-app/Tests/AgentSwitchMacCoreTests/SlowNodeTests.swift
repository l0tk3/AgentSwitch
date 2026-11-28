import Foundation
import XCTest
@testable import AgentSwitchMacCore

/// Another node over a slow link (docs/mesh-v0.md §5.2 慢网络, user #801): a longer wait, one more try for a read, the
/// row saying Slow.
final class SlowNodeTests: XCTestCase {
    func testACallToAnotherNodeWaitsLongerAndAReadThatTimedOutIsAskedOnceMore() async throws {
        let fake = DispatchFakeTransport { request, n in
            if request.httpMethod == "GET" && n == 0 { throw URLError(.timedOut) }
            if request.httpMethod == "POST" { throw URLError(.timedOut) }
            return (200, Data("{}".utf8))
        }
        let remote = DaemonClient(port: 1, transport: fake).onNode("studio")
        _ = try await remote.call("GET", "/live", timeout: 3)
        XCTAssertEqual(fake.lines, ["GET /nodes/studio/live", "GET /nodes/studio/live"])
        XCTAssertEqual(fake.requests.first?.timeoutInterval, DaemonClient.remoteTimeout)
        // A change is not sent twice.
        do { _ = try await remote.call("POST", "/terminals", body: Data("{}".utf8)); XCTFail("should fail") } catch {}
        XCTAssertEqual(fake.lines.filter { $0.hasPrefix("POST") }.count, 1)
        // This Mac's own calls keep their short wait, and are not asked again.
        let local = DaemonClient(port: 1, transport: fake)
        _ = try await local.call("GET", "/health")
        XCTAssertNotEqual(fake.requests.last?.timeoutInterval, DaemonClient.remoteTimeout)
    }

    func testASlowNodeIsSaidSoWithItsRoundTrip() throws {
        let json = #"{"id":"n1","name":"studio","fingerprint":"ab","port":4713,"lan":[],"tailnet":["studio.tail1.ts.net"],"state":"online","address":"studio.tail1.ts.net","waiting":0,"slow":true,"rttMs":1400,"path":{"via":"relay","relay":"hkg"},"deviceId":"d"}"#
        let node = try JSONDecoder().decode(NodeStatus.self, from: Data(json.utf8))
        XCTAssertTrue(node.slow)
        XCTAssertEqual(NodeRow(id: "n1", name: "studio", kind: .mac, node: node, device: nil).line, "Slow · studio.tail1.ts.net · Relay hkg · 1.4 s")
        XCTAssertEqual(NodeText.menuDetail(node), "Slow")
        let old = try JSONDecoder().decode(NodeStatus.self, from: Data(#"{"id":"n2","state":"online","address":"10.0.0.2"}"#.utf8))
        XCTAssertFalse(old.slow)
        XCTAssertEqual(NodeText.rtt(850), "850 ms")
    }
}
