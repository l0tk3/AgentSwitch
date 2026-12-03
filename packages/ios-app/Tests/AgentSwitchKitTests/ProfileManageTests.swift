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
}
