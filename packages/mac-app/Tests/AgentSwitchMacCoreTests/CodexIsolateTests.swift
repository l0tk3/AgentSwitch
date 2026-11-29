import Foundation
import XCTest
@testable import AgentSwitchMacCore

/// A Codex profile given a folder of its own (docs/profiles-v0.md, user #858): what is sent, and what comes back.
final class CodexIsolateTests: XCTestCase {
    func testTheCopiesAndTheEndingOfTerminalsAreSentAndTheThreadsMovedAreSaid() async throws {
        let fake = DispatchFakeTransport { request, _ in
            (200, Data(#"{"moved":2,"agents":{}}"#.utf8))
        }
        let client = DaemonClient(port: 1, transport: fake)
        let result = try await client.isolateCodexProfile(id: "c0dex00001", carry: ["AGENTS.md", "skills"], endTerminals: true)
        XCTAssertEqual(result.moved, 2)
        XCTAssertEqual(fake.lines, ["POST /profiles/codex/c0dex00001/isolate"])
        let sent = try JSONSerialization.jsonObject(with: fake.requests[0].httpBody ?? Data()) as? [String: Any]
        XCTAssertEqual(sent?["carry"] as? [String], ["AGENTS.md", "skills"])
        XCTAssertEqual(sent?["endTerminals"] as? Bool, true)
    }

    func testAKeyProfileIsMadeWithTheCodexCopiesAskedFor() async throws {
        let fake = DispatchFakeTransport { _, _ in (201, Data(#"{"agents":{}}"#.utf8)) }
        _ = try await DaemonClient(port: 1, transport: fake).createKeyProfile(agent: "codex", name: "Relay", ciphertext: "enc:v1:x", baseUrl: nil, model: nil, copyCodex: ["AGENTS.md"])
        let sent = try JSONSerialization.jsonObject(with: fake.requests[0].httpBody ?? Data()) as? [String: Any]
        XCTAssertEqual(sent?["copyCodex"] as? [String], ["AGENTS.md"])
        XCTAssertEqual(sent?["kind"] as? String, "api")
    }
}
