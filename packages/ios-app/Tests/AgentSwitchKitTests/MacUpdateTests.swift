@testable import AgentSwitchKit
import XCTest

/// The phone's 「正在安装」 ends once the Mac tells how the install went (review #965).
final class MacUpdateTests: XCTestCase {
    func testAnInstallEndsWithTheMacsNewOutcomeOrAnotherVersion() throws {
        let refused = UpdateOutcome(ok: false, from: "1.5.11", to: "1.5.12", reason: "旧包在用", at: 1_000)
        let before = AppUpdateInfo(running: "1.5.11", staged: "1.5.12", last: refused)
        XCTAssertFalse(before.settles(before), "nothing new yet: still installing")
        XCTAssertFalse(AppUpdateInfo(running: nil, staged: nil, last: refused).settles(before), "the Mac restarting says nothing")
        // Refused again for the same reason: a new outcome, by its time.
        let again = UpdateOutcome(ok: false, from: "1.5.11", to: "1.5.12", reason: "旧包在用", at: 2_000)
        XCTAssertTrue(AppUpdateInfo(running: "1.5.11", staged: "1.5.12", last: again).settles(before))
        XCTAssertTrue(AppUpdateInfo(running: "1.5.12", staged: nil, last: refused).settles(before), "another version runs")
        XCTAssertTrue(AppUpdateInfo(running: "1.5.11", staged: "1.5.12", last: UpdateOutcome(ok: true)).settles(AppUpdateInfo(running: "1.5.11", staged: "1.5.12", last: nil)))
        // `at` is read; a Mac that does not say it still decodes.
        let said = try JSONDecoder().decode(AppUpdateInfo.self, from: Data(#"{"running":"1.5.12","staged":null,"last":{"ok":false,"reverted":true,"from":"a","to":"b","at":5,"reason":"x"}}"#.utf8))
        XCTAssertEqual(said.last?.at, 5)
        XCTAssertNil(try JSONDecoder().decode(UpdateOutcome.self, from: Data(#"{"ok":true,"reverted":false,"from":"","to":"","reason":""}"#.utf8)).at)
    }

    /// Review #994 ①: the Mac restarted on the new version still carries the refusal before it a moment, the new one's
    /// outcome being written by the old copy after the new one answers.
    func testAFailureFromAnotherVersionIsNotShownAndTheWaitGoesOnForThisInstallsOutcome() {
        let refused = UpdateOutcome(ok: false, from: "2026-12-14T10:00:00Z", to: "2026-12-14T12:00:00Z", reason: "旧包在用", at: 1_000)
        let before = AppUpdateInfo(running: "2026-12-14T10:00:00Z", staged: "2026-12-14T12:00:00Z", last: refused)
        XCTAssertEqual(before.failure, refused, "the refusal is about the version running")
        let first = AppUpdateInfo(running: "2026-12-14T12:00:00Z", staged: nil, last: refused)
        XCTAssertNil(first.failure, "another version runs: the refusal is an older one's")
        XCTAssertNil(AppUpdateInfo(running: "x", staged: nil, last: UpdateOutcome(ok: true, from: "y")).failure)
        // Put back: the version tried from runs again, and the failure shows.
        let back = UpdateOutcome(ok: false, reverted: true, from: "2026-12-14T10:00:00Z", reason: "未启动", at: 2_000)
        XCTAssertEqual(AppUpdateInfo(running: "2026-12-14T10:00:00Z", staged: nil, last: back).failure, back)
        // Not said (a Mac before `from`, or not running from a bundle): shown as before.
        XCTAssertNotNil(AppUpdateInfo(running: "a", staged: nil, last: UpdateOutcome(ok: false, reason: "r")).failure)
        XCTAssertNotNil(AppUpdateInfo(running: nil, staged: nil, last: refused).failure)

        let asked = Date(timeIntervalSince1970: 0)
        var wait = InstallWait(before: before, asked: asked)
        XCTAssertEqual(wait.step(nil, at: asked.addingTimeInterval(3)), .waiting, "the Mac restarting")
        XCTAssertEqual(wait.step(first, at: asked.addingTimeInterval(6)), .waiting, "new version, old outcome: ask again")
        let done = UpdateOutcome(ok: true, from: "2026-12-14T10:00:00Z", to: "2026-12-14T12:00:00Z", at: 3_000)
        XCTAssertEqual(wait.step(AppUpdateInfo(running: "2026-12-14T12:00:00Z", staged: nil, last: done), at: asked.addingTimeInterval(9)), .done)

        // The old copy never writes it: the new version running ends the wait after a short while.
        var quiet = InstallWait(before: before, asked: asked)
        XCTAssertEqual(quiet.step(first, at: asked.addingTimeInterval(6)), .waiting)
        XCTAssertEqual(quiet.step(nil, at: asked.addingTimeInterval(12)), .waiting)
        XCTAssertEqual(quiet.step(first, at: asked.addingTimeInterval(6 + InstallWait.grace)), .done)

        // Review #1010: the new version seen, then the old one again — what was seen is void.
        var flip = InstallWait(before: before, asked: asked)
        XCTAssertEqual(flip.step(first, at: asked.addingTimeInterval(6)), .waiting)
        XCTAssertEqual(flip.step(before, at: asked.addingTimeInterval(9)), .waiting)
        XCTAssertNil(flip.newSince)
        XCTAssertEqual(flip.step(first, at: asked.addingTimeInterval(22)), .waiting, "seen again: a whole grace anew")
        XCTAssertEqual(flip.step(first, at: asked.addingTimeInterval(22 + InstallWait.grace)), .done)
        var undone = InstallWait(before: before, asked: asked)
        XCTAssertEqual(undone.step(first, at: asked.addingTimeInterval(6)), .waiting)
        XCTAssertEqual(undone.step(before, at: asked.addingTimeInterval(9)), .waiting)
        XCTAssertEqual(undone.step(before, at: asked.addingTimeInterval(InstallWait.span)), .unconfirmed, "old again till the end: not known")
        // No answer between keeps what was seen.
        var gap = InstallWait(before: before, asked: asked)
        XCTAssertEqual(gap.step(first, at: asked.addingTimeInterval(6)), .waiting)
        XCTAssertEqual(gap.step(nil, at: asked.addingTimeInterval(9)), .waiting)
        XCTAssertEqual(gap.step(first, at: asked.addingTimeInterval(6 + InstallWait.grace)), .done)
    }

    /// Review #994 ②: the wait has its own end; past it with nothing told, the outcome is not known — until the Mac
    /// tells one, read when the page is back.
    func testAWaitPastItsEndIsUnconfirmedUntilTheMacTellsTheOutcome() {
        let before = AppUpdateInfo(running: "a", staged: "b", last: nil)
        let asked = Date(timeIntervalSince1970: 0)
        var wait = InstallWait(before: before, asked: asked)
        XCTAssertEqual(wait.step(before, at: asked.addingTimeInterval(InstallWait.span - 1)), .waiting)
        XCTAssertFalse(wait.unconfirmed)
        // The link was down past the end; back, the Mac says nothing new.
        XCTAssertEqual(wait.step(before, at: asked.addingTimeInterval(InstallWait.span + 60)), .unconfirmed)
        XCTAssertTrue(wait.unconfirmed)
        XCTAssertEqual(wait.step(nil, at: asked.addingTimeInterval(InstallWait.span + 90)), .unconfirmed)
        // Later it has: done.
        let refused = UpdateOutcome(ok: false, from: "a", to: "b", reason: "旧包在用", at: 9)
        XCTAssertEqual(wait.step(AppUpdateInfo(running: "a", staged: "b", last: refused), at: asked.addingTimeInterval(400)), .done)
        // Back after the end with another version running: installed.
        var late = InstallWait(before: before, asked: asked)
        XCTAssertEqual(late.step(AppUpdateInfo(running: "b", staged: nil, last: nil), at: asked.addingTimeInterval(InstallWait.span + 5)), .done)
    }

    /// #5920: ReleaseUpdateInfo decoding (notes, publishedAt, releaseUrl, progress, URL safety) and API routes.
    func testReleaseUpdateChangelogDecodingAndRoutes() async throws {
        let fullJson = """
        {
          "current": "1.5.54",
          "supported": true,
          "phase": "checked",
          "available": "1.5.55",
          "notes": "  - Added subagent viewer\\n- Added changelog sheet  ",
          "publishedAt": "2026-12-26T08:30:00Z",
          "releaseUrl": "https://github.com/l0tk3/AgentSwitch/releases/tag/v1.5.55",
          "progress": {"stage": "downloading", "downloaded": 50, "total": 200}
        }
        """
        let full = try JSONDecoder().decode(ReleaseUpdateInfo.self, from: Data(fullJson.utf8))
        XCTAssertEqual(full.current, "1.5.54")
        XCTAssertEqual(full.available, "1.5.55")
        XCTAssertEqual(full.notes, "- Added subagent viewer\n- Added changelog sheet")
        XCTAssertEqual(full.publishedDateText, "2026-12-26")
        XCTAssertEqual(full.validatedReleaseURL?.absoluteString, "https://github.com/l0tk3/AgentSwitch/releases/tag/v1.5.55")
        XCTAssertTrue(full.hasChangelog)
        XCTAssertEqual(full.progress?.percent, 25)

        // Older daemon without changelog fields & non-HTTPS URL rejection
        let minimal = try JSONDecoder().decode(ReleaseUpdateInfo.self, from: Data(#"{"current":"1.5.50","supported":true,"phase":"checked","available":"1.5.51","notes":"   ","releaseUrl":"javascript:alert(1)"}"#.utf8))
        XCTAssertNil(minimal.notes)
        XCTAssertNil(minimal.validatedReleaseURL)
        XCTAssertFalse(minimal.hasChangelog)
        XCTAssertNil(minimal.publishedDateText)

        // Routes + 404 compatibility
        let transport = FakeTransport { req, _ in
            switch (req.httpMethod, req.url?.path) {
            case ("GET", "/update/release"):
                return (Data(fullJson.utf8), httpResponse(req.url))
            case ("POST", "/update/release/check"):
                return (Data(fullJson.utf8), httpResponse(req.url))
            case ("POST", "/update/release/prepare"):
                return (Data(#"{"current":"1.5.54","supported":true,"phase":"downloading","available":"1.5.55"}"#.utf8), httpResponse(req.url))
            case ("POST", "/update/release/install"):
                return (Data(#"{"current":"1.5.54","supported":true,"phase":"installing","available":"1.5.55","staged":"1.5.55"}"#.utf8), httpResponse(req.url))
            default:
                return (json(["error": "not found"]), httpResponse(req.url, status: 404))
            }
        }
        let api = AgentSwitchAPI(endpoints: FixedEndpoint(APIEndpoint(host: "192.168.1.5", port: 4400, kind: .lan)), transport: transport, token: "tok")
        let fetched = try await api.releaseUpdate()
        XCTAssertEqual(fetched?.available, "1.5.55")
        let checked = try await api.checkReleaseUpdate()
        XCTAssertEqual(checked.notes, "- Added subagent viewer\n- Added changelog sheet")
        let prepped = try await api.prepareReleaseUpdate(version: "1.5.55")
        XCTAssertEqual(prepped.phase, "downloading")
        let installed = try await api.installReleaseUpdate(version: "1.5.55")
        XCTAssertEqual(installed.phase, "installing")

        let oldTransport = FakeTransport { req, _ in (json(["error": "not found"]), httpResponse(req.url, status: 404)) }
        let oldApi = AgentSwitchAPI(endpoints: FixedEndpoint(APIEndpoint(host: "192.168.1.5", port: 4400, kind: .lan)), transport: oldTransport, token: "tok")
        let nilRelease = try await oldApi.releaseUpdate()
        XCTAssertNil(nilRelease)
    }
}
