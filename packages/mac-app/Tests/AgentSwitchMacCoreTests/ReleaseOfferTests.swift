import XCTest
@testable import AgentSwitchMacCore

/// The newest release offered in the window and the menu (lead #3512).
final class ReleaseOfferTests: XCTestCase {
    private func state(_ json: String) throws -> NodeReleaseUpdate {
        try JSONDecoder().decode(NodeReleaseUpdate.self, from: Data(json.utf8))
    }

    func testANewerReleaseIsOfferedUnlessSkipped() throws {
        let found = try state(#"{"current":"1.5.23","supported":true,"phase":"checked","available":"1.5.24"}"#)
        XCTAssertEqual(ReleaseOffer.offered(found, skipped: nil), "1.5.24")
        XCTAssertNil(ReleaseOffer.offered(found, skipped: "1.5.24"), "the skipped version stays quiet")
        XCTAssertNil(ReleaseOffer.offered(found, skipped: "1.5.30"), "so does one older than the skipped")
        XCTAssertEqual(ReleaseOffer.offered(found, skipped: "1.5.23"), "1.5.24", "a newer one than the skipped is offered again")
        XCTAssertEqual(ReleaseOffer.offered(found, skipped: "not a version"), "1.5.24")
    }

    func testNothingIsOfferedWithoutANewerReleaseThisMacCanInstall() throws {
        XCTAssertNil(ReleaseOffer.offered(nil, skipped: nil))
        XCTAssertNil(ReleaseOffer.offered(try state(#"{"current":"1.5.23","supported":true,"phase":"checked"}"#), skipped: nil))
        let unsupported = try state(#"{"current":"1.5.23","supported":false,"reason":"x","phase":"checked","available":"1.5.24"}"#)
        XCTAssertNil(ReleaseOffer.offered(unsupported, skipped: nil), "not run from the app: nothing to install")
    }

    func testTheLineFollowsTheService() throws {
        func line(_ json: String, problem: String? = nil) throws -> ReleaseOffer.Line {
            ReleaseOffer.line(try state(json), offered: "1.5.24", problem: problem)
        }
        let checked = try line(#"{"current":"1.5.23","supported":true,"phase":"checked","available":"1.5.24"}"#)
        XCTAssertEqual(checked.text, "AgentSwitch 1.5.24 可以更新")
        XCTAssertTrue(checked.actionable)
        let downloading = try line(#"{"current":"1.5.23","supported":true,"phase":"downloading","available":"1.5.24"}"#)
        XCTAssertFalse(downloading.actionable)
        XCTAssertTrue(downloading.busy)
        let ready = try line(#"{"current":"1.5.23","supported":true,"phase":"ready","available":"1.5.24","staged":"1.5.24"}"#)
        XCTAssertEqual(ready.text, "AgentSwitch 1.5.24 已下载并校验，可以安装")
        XCTAssertTrue(ready.actionable)
        let failed = try line(#"{"current":"1.5.23","supported":true,"phase":"failed","available":"1.5.24","error":"校验不符"}"#)
        XCTAssertEqual(failed.text, "AgentSwitch 1.5.24 下载失败：校验不符")
        XCTAssertTrue(failed.bad)
        XCTAssertTrue(failed.actionable, "Update… tries again")
        let refused = try line(#"{"current":"1.5.23","supported":true,"phase":"checked","available":"1.5.24"}"#, problem: "更新正在进行")
        XCTAssertTrue(refused.bad)
        XCTAssertTrue(refused.actionable)
        XCTAssertFalse(try line(#"{"current":"1.5.23","supported":true,"phase":"installing","available":"1.5.24","staged":"1.5.24"}"#).actionable)
        // No full stop anywhere (user #1793).
        for text in [checked.text, downloading.text, ready.text, failed.text, refused.text] { XCTAssertFalse(text.contains("。"), text) }
    }

    func testDownloadProgressFormattingAndFallback() throws {
        let half = try state(#"{"current":"1.5.39","supported":true,"phase":"downloading","available":"1.5.40","progress":{"stage":"downloading","downloaded":26214400,"total":52428800}}"#)
        XCTAssertEqual(half.progress?.fraction, 0.5)
        XCTAssertEqual(half.progress?.percent, 50)
        let halfLine = ReleaseOffer.line(half, offered: "1.5.40", problem: nil)
        XCTAssertEqual(halfLine.text, "正在下载 AgentSwitch 1.5.40 · 50% · 25.0 / 50.0 MB")
        XCTAssertEqual(halfLine.progress, half.progress)
        XCTAssertEqual(ReleaseOffer.englishProgressSummary(half.progress!), "Downloading update · 50% (25.0 / 50.0 MB)")

        let unknownTotal = try state(#"{"current":"1.5.39","supported":true,"phase":"downloading","available":"1.5.40","progress":{"stage":"downloading","downloaded":3145728}}"#)
        XCTAssertNil(unknownTotal.progress?.fraction)
        XCTAssertNil(unknownTotal.progress?.percent)
        XCTAssertEqual(ReleaseOffer.line(unknownTotal, offered: "1.5.40", problem: nil).text, "正在下载 AgentSwitch 1.5.40 · 3.0 MB")
        XCTAssertEqual(ReleaseOffer.englishProgressSummary(unknownTotal.progress!), "Downloading update · 3.0 MB")

        let verifying = try state(#"{"current":"1.5.39","supported":true,"phase":"downloading","available":"1.5.40","progress":{"stage":"verifying","downloaded":52428800,"total":52428800}}"#)
        XCTAssertEqual(verifying.progress?.isVerifying, true)
        XCTAssertEqual(verifying.progress?.fraction, 1.0)
        XCTAssertEqual(ReleaseOffer.line(verifying, offered: "1.5.40", problem: nil).text, "正在校验 AgentSwitch 1.5.40")
        XCTAssertEqual(ReleaseOffer.englishProgressSummary(verifying.progress!), "Verifying package…")

        let starting = try state(#"{"current":"1.5.39","supported":true,"phase":"downloading","available":"1.5.40","progress":{"stage":"downloading","downloaded":0}}"#)
        XCTAssertEqual(ReleaseOffer.line(starting, offered: "1.5.40", problem: nil).text, "正在下载 AgentSwitch 1.5.40")
        XCTAssertEqual(ReleaseOffer.englishProgressSummary(starting.progress!), "Downloading update…")

        let legacy = try state(#"{"current":"1.5.39","supported":true,"phase":"downloading","available":"1.5.40"}"#)
        XCTAssertNil(legacy.progress)
        XCTAssertEqual(ReleaseOffer.line(legacy, offered: "1.5.40", problem: nil).text, "正在下载并校验 AgentSwitch 1.5.40")

        // Clamped against overrun or negative input.
        let overrun = NodeReleaseUpdate.Progress(stage: "downloading", downloaded: 200, total: 100)
        XCTAssertEqual(overrun.fraction, 1.0)
        XCTAssertEqual(overrun.percent, 100)
        XCTAssertEqual(ReleaseOffer.progressSummary(overrun), "100% · 100 B / 100 B")
        for s in [halfLine.text, ReleaseOffer.line(unknownTotal, offered: "1.5.40", problem: nil).text, ReleaseOffer.line(verifying, offered: "1.5.40", problem: nil).text, ReleaseOffer.line(starting, offered: "1.5.40", problem: nil).text] {
            XCTAssertFalse(s.contains("。"), s)
        }
    }

    func testChangelogMetadataDecodingAndValidation() throws {
        let withNotes = try state("""
        {
          "current": "1.5.54",
          "supported": true,
          "phase": "checked",
          "available": "1.5.55",
          "notes": "- Subagent drill-down modal\\n- Concise release changelog viewer",
          "publishedAt": "2026-12-26T08:30:00Z",
          "releaseUrl": "https://github.com/agentswitch/AgentSwitch/releases/tag/v1.5.55"
        }
        """)
        XCTAssertTrue(withNotes.hasChangelog)
        XCTAssertEqual(withNotes.notes, "- Subagent drill-down modal\n- Concise release changelog viewer")
        XCTAssertNotNil(withNotes.publishedDate)
        XCTAssertEqual(withNotes.releaseURL?.absoluteString, "https://github.com/agentswitch/AgentSwitch/releases/tag/v1.5.55")

        // Legacy daemon response omits notes/publishedAt/releaseUrl.
        let legacy = try state(#"{"current":"1.5.54","supported":true,"phase":"checked","available":"1.5.55"}"#)
        XCTAssertNil(legacy.notes)
        XCTAssertNil(legacy.publishedDate)
        XCTAssertNil(legacy.releaseURL)
        XCTAssertFalse(legacy.hasChangelog)

        // Blank strings and non-HTTPS URLs are ignored safely.
        let sanitized = try state("""
        {
          "current": "1.5.54",
          "supported": true,
          "phase": "checked",
          "available": "1.5.55",
          "notes": "   \\n  ",
          "publishedAt": "not-a-date",
          "releaseUrl": "javascript:alert(1)"
        }
        """)
        XCTAssertNil(sanitized.notes)
        XCTAssertNil(sanitized.publishedDate)
        XCTAssertNil(sanitized.releaseURL)
        XCTAssertFalse(sanitized.hasChangelog)

        // Notes without available version never claim a changelog for an update.
        let noUpdate = try state(#"{"current":"1.5.55","supported":true,"phase":"checked","notes":"- stray"}"#)
        XCTAssertFalse(noUpdate.hasChangelog)
    }
}
