import XCTest
@testable import AgentSwitchMacCore

/// The Camoufox version table (camoufox-versions/brief.md): what `GET /browser/engine/versions` says, and the words
/// of its columns and of the confirmation before an install. Made-up sizes and dates.
final class EngineVersionsTests: XCTestCase {
    private let answer = #"""
    {"rows":[
      {"version":"159.0-beta.44","firefox":159,"prerelease":true,"publishedAt":1796601600000,"bytes":1400000000,"installed":false,"playwright":"1.65.2","playwrightBytes":13500000},
      {"version":"165.0-beta.50","firefox":165,"prerelease":false,"publishedAt":1796515200000,"bytes":1500000000,"installed":false,"playwright":null},
      {"version":"156.0.1-beta.39","firefox":156,"prerelease":true,"publishedAt":1794268800000,"bytes":1289764252,"installed":true,"playwright":"current"}],
     "playwright":{"version":"1.64.0","active":"bundled","firefox":"156.0"},"checkedAt":1,"problem":"无法读取 playwright-core 1.67.0：HTTP 500"}
    """#

    func testTheTableAsTheServiceSaysIt() throws {
        let v = try JSONDecoder().decode(BrowserEngineVersions.self, from: Data(answer.utf8))
        XCTAssertEqual(v.rows.map(\.version), ["159.0-beta.44", "165.0-beta.50", "156.0.1-beta.39"])
        XCTAssertEqual(v.rows.map(\.playwright), [.version("1.65.2"), .none, .current])
        XCTAssertEqual(v.rows.map(\.installable), [true, false, false])
        XCTAssertEqual(v.rows[0].playwrightBytes, 13_500_000)
        XCTAssertEqual(v.playwright, "1.64.0")
        XCTAssertTrue(v.bundled)
        XCTAssertEqual(v.problem, "无法读取 playwright-core 1.67.0：HTTP 500")
        let empty = try JSONDecoder().decode(BrowserEngineVersions.self, from: Data(#"{"rows":[],"problem":"无法读取可用的版本：HTTP 403"}"#.utf8))
        XCTAssertEqual(empty.rows, [])
        XCTAssertEqual(empty.problem, "无法读取可用的版本：HTTP 403")
    }

    func testTheColumnsWords() throws {
        let v = try JSONDecoder().decode(BrowserEngineVersions.self, from: Data(answer.utf8))
        XCTAssertEqual(v.rows.map { BrowserEngineVersionsText.playwright($0, bundled: true) }, ["1.65.2", "—", "自带"])
        XCTAssertEqual(BrowserEngineVersionsText.playwright(v.rows[2], bundled: false), "当前")
        XCTAssertEqual(v.rows.map(BrowserEngineVersionsText.channel), ["预发布", "正式", "预发布"])
        XCTAssertEqual(BrowserEngineVersionsText.date(v.rows[0]), "2026-12-07")
        XCTAssertNil(BrowserEngineVersionsText.refusal(v.rows[0]))
        XCTAssertEqual(BrowserEngineVersionsText.refusal(v.rows[1]), "没有能驱动 Firefox 165 的 Playwright 正式版，无法安装")
        XCTAssertEqual(BrowserEngineVersionsText.refusal(v.rows[2]), "这是当前安装的版本")
    }

    func testWaitingReasonFromServiceIsShownAndStaysUninstallable() throws {
        let json = #"""
        {"rows":[
          {"version":"159.0-beta.44","firefox":159,"prerelease":true,"publishedAt":1796601600000,"bytes":1400000000,"installed":false,"playwright":null,"reason":"等 Camoufox 支持"},
          {"version":"165.0-beta.50","firefox":165,"prerelease":false,"publishedAt":1796515200000,"bytes":1500000000,"installed":false,"playwright":null,"reason":"  "}],
         "playwright":{"version":"1.64.0","active":"bundled","firefox":"156.0"}}
        """#
        let v = try JSONDecoder().decode(BrowserEngineVersions.self, from: Data(json.utf8))
        XCTAssertEqual(v.rows[0].playwright, .none)
        XCTAssertEqual(v.rows[0].reason, "等 Camoufox 支持")
        XCTAssertFalse(v.rows[0].installable)
        XCTAssertEqual(BrowserEngineVersionsText.playwright(v.rows[0], bundled: true), "等 Camoufox 支持")
        XCTAssertEqual(BrowserEngineVersionsText.refusal(v.rows[0]), "等 Camoufox 支持，暂不能安装")
        XCTAssertNil(v.rows[1].reason)
        XCTAssertEqual(BrowserEngineVersionsText.playwright(v.rows[1], bundled: true), "—")
        XCTAssertEqual(BrowserEngineVersionsText.refusal(v.rows[1]), "没有能驱动 Firefox 165 的 Playwright 正式版，无法安装")
    }

    func testTheConfirmationSaysWhatComes() {
        let with = BrowserEngineVersions.Row(version: "159.0-beta.43", firefox: 159, bytes: 1_390_000_000, playwright: .version("1.65.2"), playwrightBytes: 13_500_000)
        XCTAssertEqual(BrowserEngineVersionsText.confirmTitle(with), "安装 Camoufox 159.0-beta.43？")
        XCTAssertEqual(BrowserEngineVersionsText.confirm(with, bundled: true), """
        下载约 1.40 GB：Camoufox 1.39 GB，Playwright 1.65.2 14 MB
        Playwright 会一起换成 1.65.2（Firefox 159）
        装好后浏览器会重启，标签页随后恢复
        自检未通过时不切换，继续使用原来的版本
        """)
        let alone = BrowserEngineVersions.Row(version: "156.0.1-beta.40", firefox: 156, prerelease: true, bytes: 1_290_000_000, playwright: .current)
        XCTAssertEqual(BrowserEngineVersionsText.confirm(alone, bundled: true), """
        下载约 1.29 GB
        Playwright 不变，继续使用应用自带的版本
        这是预发布版本
        装好后浏览器会重启，标签页随后恢复
        自检未通过时不切换，继续使用原来的版本
        """)
    }

    func testTheCallsGoAsTheServiceTakesThem() async throws {
        let body = answer
        let transport = StubTransport { request in request.httpMethod == "GET" ? (200, body) : (202, #"{"ok":true}"#) }
        let client = DaemonClient(port: 1, transport: transport)
        let v = try await client.engineVersions()
        XCTAssertEqual(v.rows.count, 3)
        try await client.installEngine(camoufox: "159.0-beta.43", playwright: "1.65.2")
        try await client.installEngine(camoufox: "156.0.1-beta.40", playwright: nil)
        let sent = transport.requests.map { "\($0.httpMethod!) \($0.url!.path)" }
        XCTAssertEqual(sent, ["GET /browser/engine/versions", "POST /browser/engine/update", "POST /browser/engine/update"])
        let both = try XCTUnwrap(JSONSerialization.jsonObject(with: transport.requests[1].httpBody!) as? [String: String])
        XCTAssertEqual(both, ["camoufox": "159.0-beta.43", "playwright": "1.65.2"])
        let alone = try XCTUnwrap(JSONSerialization.jsonObject(with: transport.requests[2].httpBody!) as? [String: String])
        XCTAssertEqual(alone, ["camoufox": "156.0.1-beta.40"], "the Playwright in use stays: none sent")
    }
}
