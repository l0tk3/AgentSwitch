import Foundation
import XCTest
@testable import AgentSwitchMacCore

/// A key profile through a relay (docs/profiles-v0.md §3.6, users #836 and #839): the address corrected to `/v1`, a web
/// page said to be one, and a new terminal under it offered the relay's models.
final class KeyRelayTests: XCTestCase {
    func testTheListAnswerCarriesTheCorrectedAddressAndAPageIsSaidToBeOne() throws {
        let fixed = try JSONDecoder().decode(ProfileModelsAnswer.self, from: Data(#"{"models":["gpt-6-sol","gpt-daybreak-blue-latest"],"baseUrl":"https://relay.example/v1"}"#.utf8))
        XCTAssertEqual(fixed.models, ["gpt-6-sol", "gpt-daybreak-blue-latest"])
        XCTAssertEqual(fixed.corrected, "https://relay.example/v1")
        XCTAssertNil(fixed.problem)
        let plain = try JSONDecoder().decode(ProfileModelsAnswer.self, from: Data(#"{"models":["m"]}"#.utf8))
        XCTAssertNil(plain.corrected)
        let page = try JSONDecoder().decode(ProfileModelsAnswer.self, from: Data(#"{"page":true}"#.utf8))
        XCTAssertEqual(page, .page)
        XCTAssertNil(page.models)
        XCTAssertTrue(page.problem?.contains("web page") == true)
    }

    func testEachKeyProfilesModelsComeWithTheList() throws {
        let json = #"{"terminals":[],"agents":["codex"],"models":{"codex":[{"id":"gpt-6-sol","name":"GPT-6-Sol"}]},"profileModels":{"codex":{"k1":{"models":[{"id":"gpt-daybreak-blue-latest","name":"gpt-daybreak-blue-latest"},{"id":"gpt-6-sol","name":"gpt-6-sol"}],"default":"gpt-daybreak-blue-latest"}}}}"#
        let list = try JSONDecoder().decode(TerminalList.self, from: Data(json.utf8))
        XCTAssertEqual(list.profileModels["codex"]?["k1"]?.models.map(\.id), ["gpt-daybreak-blue-latest", "gpt-6-sol"])
        XCTAssertEqual(list.profileModels["codex"]?["k1"]?.default, "gpt-daybreak-blue-latest")
        // A service from before: none.
        let old = try JSONDecoder().decode(TerminalList.self, from: Data(#"{"terminals":[],"agents":["codex"]}"#.utf8))
        XCTAssertTrue(old.profileModels.isEmpty)
    }
}
