import XCTest
@testable import AgentSwitchMacCore

/// 设置 › Agents › New Sessions Use ACP (acp-build/brief.md, user #145): the three calls, on this Mac and through a node,
/// and a service from before them said so.
final class AcpSettingsTests: XCTestCase {
    private static let answer = #"{"agents":{"codex":{"on":false,"ready":false,"needs":"install","version":null},"grok":{"on":false,"ready":true,"needs":null,"version":null},"agy":{"on":true,"ready":true,"needs":null,"version":null},"claude-code":{"on":false,"ready":true,"needs":null,"version":"0.30.0"}}}"#

    func testReadSetAndInstallSayWhatTheyAreFor() async throws {
        let transport = StubTransport { _ in (200, Self.answer) }
        let here = DaemonClient(port: 4711, transport: transport)
        let read = try await here.acpSettings()
        XCTAssertEqual(read.agents["codex"], AcpAgent(on: false, ready: false, needs: "install", version: nil))
        XCTAssertTrue(read.agents["codex"]!.needsInstall)
        XCTAssertEqual(read.agents["grok"], AcpAgent(on: false, ready: true, needs: nil, version: nil))
        XCTAssertFalse(read.agents["grok"]!.needsInstall)
        XCTAssertFalse(read.agents["agy"]!.needsInstall)
        XCTAssertEqual(read.agents["claude-code"]?.version, "0.30.0")
        _ = try await here.setAcp(agent: "agy", on: false)
        _ = try await here.installAcp(agent: "codex")
        XCTAssertEqual(transport.requests.map { "\($0.httpMethod ?? "") \($0.url!.path)" }, ["GET /settings/acp", "PUT /settings/acp", "POST /settings/acp/install"])
        let put = try JSONSerialization.jsonObject(with: transport.requests[1].httpBody!) as! [String: Any]
        XCTAssertEqual(put["agent"] as? String, "agy")
        XCTAssertEqual(put["on"] as? Bool, false)
        let install = try JSONSerialization.jsonObject(with: transport.requests[2].httpBody!) as! [String: Any]
        XCTAssertEqual(install as NSDictionary, ["agent": "codex"])
    }

    func testAnotherNodesAreItsOwn() async throws {
        let transport = StubTransport { _ in (200, Self.answer) }
        let there = DaemonClient(port: 4711, transport: transport).onNode("mini")
        _ = try await there.acpSettings()
        _ = try await there.setAcp(agent: "codex", on: true)
        _ = try await there.installAcp(agent: "codex")
        XCTAssertEqual(transport.requests.map { "\($0.httpMethod ?? "") \($0.url!.path)" }, ["GET /nodes/mini/settings/acp", "PUT /nodes/mini/settings/acp", "POST /nodes/mini/settings/acp/install"])
    }

    func testAnInstallGoingOnAndWhyOneFailedAreRead() throws {
        let s = try JSONDecoder().decode(AcpSettings.self, from: Data(#"{"agents":{"pi":{"on":false,"ready":false,"needs":"install","version":null,"installing":true},"codex":{"on":false,"ready":false,"needs":"install","version":null,"error":"npm: network unreachable"}}}"#.utf8))
        XCTAssertEqual(s.agents["pi"]?.installing, true)
        XCTAssertEqual(s.agents["codex"]?.error, "npm: network unreachable")
    }

    func testThePagesOrderThenAnyOther() throws {
        let s = try JSONDecoder().decode(AcpSettings.self, from: Data(Self.answer.replacingOccurrences(of: #"{"agents":{"#, with: #"{"agents":{"zeta":{"on":false,"ready":true,"needs":null,"version":null},"#).utf8))
        XCTAssertEqual(s.ordered(["claude-code", "codex", "opencode", "pi", "grok", "agy"]).map(\.id), ["claude-code", "codex", "grok", "agy", "zeta"])
    }

    func testAServiceFromBeforeTheSwitchesIsSaidSo() async {
        for answer in ["404 Not Found", #"{"error":"not found"}"#] {
            let old = DaemonClient(port: 4711, transport: StubTransport { _ in (404, answer) }).onNode("mini")
            do { _ = try await old.acpSettings(); XCTFail("a 404 is no answer") }
            catch { XCTAssertEqual(AcpSettings.problem(error), AcpSettings.tooOld, answer) }
        }
        XCTAssertNil(AcpSettings.problem(DaemonError.http(status: 400, message: "unknown agent")))
        XCTAssertNil(AcpSettings.problem(DaemonError.http(status: 404, message: "no such agent")))
    }
}
