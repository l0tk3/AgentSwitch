import XCTest
@testable import AgentSwitchKit

/// 设置 › Profiles on the phone (user #888): what the Mac says of each profile, and of what it has installed.
final class ProfileManageTests: XCTestCase {
    func testAProfilesFolderItsKeysAddressAndWhatCanBeMadeAreRead() throws {
        let json = #"{"agents":{"codex":{"current":"default","creatable":true,"kinds":["subscription","api"],"profiles":[{"id":"default","name":"Default","kind":"subscription","account":"me@example.com"},{"id":"c0dex00001","name":"relay","kind":"api","isolated":true,"color":"sand","api":{"baseUrl":"https://relay.example/v1","model":"gpt-daybreak-blue-latest"}}]}}}"#
        struct Reply: Decodable { let agents: [String: ProfileChoices] }
        let codex = try JSONDecoder().decode(Reply.self, from: Data(json.utf8)).agents["codex"]!
        XCTAssertTrue(codex.creatable)
        XCTAssertEqual(codex.kinds, ["subscription", "api"])
        let relay = codex.profiles[1]
        XCTAssertTrue(relay.paysByKey)
        XCTAssertTrue(relay.isolated)
        XCTAssertEqual(relay.baseUrl, "https://relay.example/v1")
        XCTAssertEqual(relay.model, "gpt-daybreak-blue-latest")
        XCTAssertFalse(codex.profiles[0].isolated)
        // A Mac from before says none of these.
        let old = try JSONDecoder().decode(ProfileChoices.self, from: Data(#"{"current":"default","profiles":[{"id":"default","name":"Default"}]}"#.utf8))
        XCTAssertFalse(old.creatable)
        XCTAssertEqual(old.kinds, [])
    }

    func testAddOnsAndHealthAreRead() throws {
        let json = #"{"agent":"grok","kinds":["mcp","skills"],"profiles":[{"id":"default","items":[{"kind":"mcp","name":"notion","shared":false,"enabled":false,"transport":"stdio","command":"npx -y pkg"},{"kind":"skills","name":"pdf","shared":true,"about":"PDFs"}]}]}"#
        let data = try JSONDecoder().decode(ProfileAddons.self, from: Data(json.utf8))
        let items = data.items(of: "default")
        XCTAssertEqual(items.map(\.id), ["mcp/notion", "skills/pdf"])
        XCTAssertFalse(items[0].isOn)
        XCTAssertFalse(items[0].isFile)
        XCTAssertTrue(items[1].isFile)
        XCTAssertEqual(ProfileAddons.title("workflows"), "Workflows")
        let health = try JSONDecoder().decode(ProfileHealth.self, from: Data(#"{"status":"warning","checkedAt":1,"message":"5% left","windows":[]}"#.utf8))
        XCTAssertEqual(health.word, "Warning")
    }

    /// Audit #16: `defaultKey` decoding, `POST /profiles/models` probe answers & `PUT /profiles/:agent/default/api` clear.
    func testDefaultKeyAndProfileModelsProbe() async throws {
        let withDefaultKey = try JSONDecoder().decode(ProfileChoices.self, from: Data(#"{"current":"default","creatable":true,"kinds":["api"],"defaultKey":true,"profiles":[{"id":"default","name":"Default"}]}"#.utf8))
        XCTAssertEqual(withDefaultKey.defaultKey, true)
        let withoutDefaultKey = try JSONDecoder().decode(ProfileChoices.self, from: Data(#"{"current":"default","profiles":[{"id":"default","name":"Default"}]}"#.utf8))
        XCTAssertNil(withoutDefaultKey.defaultKey)

        // All ProfileModelsAnswer cases.
        let list = try JSONDecoder().decode(ProfileModelsAnswer.self, from: Data(#"{"models":["gemini-4-neon-high",""],"baseUrl":"https://relay.example/v1"}"#.utf8))
        XCTAssertEqual(list.models, ["gemini-4-neon-high"])
        XCTAssertEqual(list.corrected, "https://relay.example/v1")
        XCTAssertFalse(list.failed)
        XCTAssertNil(list.problem)
        let empty = try JSONDecoder().decode(ProfileModelsAnswer.self, from: Data(#"{"models":[]}"#.utf8))
        XCTAssertNil(empty.models)
        XCTAssertFalse(empty.failed)
        XCTAssertNotNil(empty.problem)
        let page = try JSONDecoder().decode(ProfileModelsAnswer.self, from: Data(#"{"page":true}"#.utf8))
        XCTAssertTrue(page.failed)
        XCTAssertTrue(page.problem?.contains("/v1") == true)
        let refused = try JSONDecoder().decode(ProfileModelsAnswer.self, from: Data(#"{"refused":401}"#.utf8))
        XCTAssertTrue(refused.failed)
        XCTAssertTrue(refused.problem?.contains("401") == true)
        let unlisted = try JSONDecoder().decode(ProfileModelsAnswer.self, from: Data(#"{"unlisted":true}"#.utf8))
        XCTAssertFalse(unlisted.failed)
        XCTAssertNotNil(unlisted.problem)
        let status = try JSONDecoder().decode(ProfileModelsAnswer.self, from: Data(#"{"status":502}"#.utf8))
        XCTAssertTrue(status.failed)
        XCTAssertTrue(status.problem?.contains("502") == true)
        let unreachable = try JSONDecoder().decode(ProfileModelsAnswer.self, from: Data(#"{"unreachable":"ECONNREFUSED"}"#.utf8))
        XCTAssertTrue(unreachable.failed)
        XCTAssertTrue(unreachable.problem?.contains("ECONNREFUSED") == true)

        // Request payloads for profileModels (sealed key vs saved profile) and clearDefaultApi.
        let lan = APIEndpoint(host: "192.168.1.5", port: 4713, kind: .lan)
        let transport = FakeTransport { req, _ in
            switch (req.httpMethod ?? "", req.url?.path ?? "") {
            case ("POST", "/profiles/models"):
                return (Data(#"{"models":["gemini-4-neon-high"]}"#.utf8), httpResponse(req.url))
            case ("PUT", "/profiles/agy/default/api"):
                return (Data(#"{"agents":{"agy":{"current":"default","creatable":true,"kinds":["api"],"defaultKey":true,"profiles":[{"id":"default","name":"Default","kind":"subscription"}]}}}"#.utf8), httpResponse(req.url))
            default:
                return (Data("{}".utf8), httpResponse(req.url, status: 404))
            }
        }
        let api = AgentSwitchAPI(endpoints: FixedEndpoint(lan), transport: transport, token: "tok")
        let a1 = try await api.profileModels(agent: "agy", id: "default", key: "enc:v1:k", baseUrl: nil)
        XCTAssertEqual(a1.models, ["gemini-4-neon-high"])
        let a2 = try await api.profileModels(agent: "agy", id: "default", key: nil, baseUrl: "https://relay.example/v1")
        XCTAssertEqual(a2.models, ["gemini-4-neon-high"])
        let cleared = try await api.clearDefaultApi(agent: "agy")
        XCTAssertEqual(cleared["agy"]?.profiles.first?.paysByKey, false)

        func body(_ i: Int) throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(transport.requests[i].httpBody)) as? [String: Any])
        }
        let b0 = try body(0)
        XCTAssertEqual(b0["agent"] as? String, "agy")
        XCTAssertEqual(b0["key"] as? String, "enc:v1:k")
        XCTAssertNil(b0["profile"], "typed key supersedes saved profile id")
        let b1 = try body(1)
        XCTAssertEqual(b1["profile"] as? String, "default")
        XCTAssertEqual(b1["baseUrl"] as? String, "https://relay.example/v1")
        XCTAssertNil(b1["key"])
        XCTAssertEqual(try body(2)["off"] as? Bool, true)
    }
}
