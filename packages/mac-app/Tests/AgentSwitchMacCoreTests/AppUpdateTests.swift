import Foundation
import XCTest
@testable import AgentSwitchMacCore

/// Swapping in a staged AgentSwitch.app (assistant-v0 §5), on bundles in a temp dir: what is offered, the swap and the
/// way back, the folder check, and the outcome left for the daemon.
final class AppUpdateTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("agentswitch-update-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        try? FileManager.default.removeItem(at: dir)
    }

    private func bundle(_ path: String, built: String, mark: String) throws -> URL {
        let app = dir.appendingPathComponent(path)
        let runtime = app.appendingPathComponent("Contents/Resources/runtime")
        try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: true)
        try "node=24\nbuilt=\(built)\n".write(to: runtime.appendingPathComponent("VERSIONS"), atomically: true, encoding: .utf8)
        try mark.write(to: app.appendingPathComponent("mark"), atomically: true, encoding: .utf8)
        let info = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "com.agentswitch.mac"], format: .xml, options: 0)
        try info.write(to: app.appendingPathComponent("Contents/Info.plist"))
        return app
    }

    private func mark(_ path: String) -> String? {
        try? String(contentsOf: dir.appendingPathComponent(path).appendingPathComponent("mark"), encoding: .utf8)
    }

    func testANewerStagedBuildIsOfferedAndAnOlderOneIsNot() throws {
        let app = try bundle("AgentSwitch.app", built: "2026-09-25T01:00:00Z", mark: "old")
        XCTAssertNil(AppUpdate.newerStaged(than: app))
        _ = try bundle("next/AgentSwitch.app", built: "2026-09-25T03:00:00Z", mark: "new")
        XCTAssertEqual(AppUpdate.newerStaged(than: app), "2026-09-25T03:00:00Z")
        _ = try bundle("next/AgentSwitch.app", built: "2026-09-24T00:00:00Z", mark: "older")
        XCTAssertNil(AppUpdate.newerStaged(than: app))
    }

    func testTheSwapKeepsTheRunningBundleAsPreviousAndTheWayBackKeepsTheFailedOne() throws {
        let app = try bundle("AgentSwitch.app", built: "2026-09-25T01:00:00Z", mark: "old")
        _ = try bundle(AppUpdate.previousName, built: "2026-09-24T00:00:00Z", mark: "older")
        _ = try bundle("next/AgentSwitch.app", built: "2026-09-25T03:00:00Z", mark: "new")
        try AppUpdate.swapIn(app: app, running: [])
        XCTAssertEqual(mark("AgentSwitch.app"), "new")
        XCTAssertEqual(mark(AppUpdate.previousName), "old", "the one before it goes")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("next").path))
        try AppUpdate.swapBack(app: app)
        XCTAssertEqual(mark("AgentSwitch.app"), "old")
        XCTAssertEqual(mark(AppUpdate.failedName), "new")
    }

    func testTheSetAsideBundleGoesOnceNothingRunsFromIt() throws {
        let app = try bundle("AgentSwitch.app", built: "2026-09-25T03:00:00Z", mark: "new")
        let previous = try bundle(AppUpdate.previousName, built: "2026-09-25T01:00:00Z", mark: "old")
        XCTAssertFalse(try AppUpdate.removePrevious(nextTo: app, running: [app, previous], identity: AppUpdate.identity(previous)))
        XCTAssertEqual(mark(AppUpdate.previousName), "old")
        XCTAssertFalse(try AppUpdate.removePrevious(nextTo: app, running: [app], identity: nil))
        XCTAssertTrue(try AppUpdate.removePrevious(nextTo: app, running: [app], identity: AppUpdate.identity(previous)))
        XCTAssertNil(mark(AppUpdate.previousName))
        XCTAssertEqual(mark("AgentSwitch.app"), "new")
        XCTAssertFalse(try AppUpdate.removePrevious(nextTo: app, running: [app], identity: "1/1"))
    }

    func testASetAsideBundleReplacedSinceItWasDecidedOnStays() throws {
        let app = try bundle("AgentSwitch.app", built: "2026-09-25T03:00:00Z", mark: "new")
        let previous = try bundle(AppUpdate.previousName, built: "2026-09-25T01:00:00Z", mark: "old")
        let decided = AppUpdate.identity(previous)
        XCTAssertNotNil(decided)
        // An install meanwhile: the running bundle set aside under the same name.
        try FileManager.default.removeItem(at: previous)
        _ = try bundle(AppUpdate.previousName, built: "2026-09-25T03:00:00Z", mark: "the running one")
        XCTAssertFalse(try AppUpdate.removePrevious(nextTo: app, running: [app], identity: decided))
        XCTAssertEqual(mark(AppUpdate.previousName), "the running one")
        XCTAssertTrue(try AppUpdate.removePrevious(nextTo: app, running: [app], identity: AppUpdate.identity(previous)))
    }

    func testAFolderOfThatNameThatIsNotAgentSwitchStays() throws {
        let app = try bundle("AgentSwitch.app", built: "2026-09-25T03:00:00Z", mark: "new")
        let other = dir.appendingPathComponent(AppUpdate.previousName)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try "mine".write(to: other.appendingPathComponent("mark"), atomically: true, encoding: .utf8)
        XCTAssertFalse(try AppUpdate.removePrevious(nextTo: app, running: [app], identity: AppUpdate.identity(other)))
        XCTAssertEqual(mark(AppUpdate.previousName), "mine")
    }

    func testASwapLeavesAnotherAppsFolderOfThatNameAndDoesNotGoOn() throws {
        let app = try bundle("AgentSwitch.app", built: "2026-09-25T01:00:00Z", mark: "old")
        _ = try bundle("next/AgentSwitch.app", built: "2026-09-25T03:00:00Z", mark: "new")
        let other = dir.appendingPathComponent(AppUpdate.previousName)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try "mine".write(to: other.appendingPathComponent("mark"), atomically: true, encoding: .utf8)
        XCTAssertNotNil(AppUpdate.previousProblem(nextTo: app, running: []))
        XCTAssertThrowsError(try AppUpdate.swapIn(app: app, running: []))
        XCTAssertEqual(mark(AppUpdate.previousName), "mine")
        XCTAssertEqual(mark("AgentSwitch.app"), "old")
        XCTAssertEqual(mark("next/AgentSwitch.app"), "new")
    }

    func testASwapLeavesASetAsideCopyStillRunning() throws {
        let app = try bundle("AgentSwitch.app", built: "2026-09-25T01:00:00Z", mark: "old")
        _ = try bundle("next/AgentSwitch.app", built: "2026-09-25T03:00:00Z", mark: "new")
        let previous = try bundle(AppUpdate.previousName, built: "2026-09-24T01:00:00Z", mark: "older")
        XCTAssertThrowsError(try AppUpdate.swapIn(app: app, running: [previous]))
        XCTAssertEqual(mark(AppUpdate.previousName), "older")
        XCTAssertEqual(mark("AgentSwitch.app"), "old")
    }

    func testASwapThatCannotFinishLeavesTheRunningBundleWhereItWas() throws {
        let app = try bundle("AgentSwitch.app", built: "2026-09-25T01:00:00Z", mark: "old")
        XCTAssertThrowsError(try AppUpdate.swapIn(app: app, running: []), "nothing staged")
        XCTAssertEqual(mark("AgentSwitch.app"), "old")
        _ = try bundle("next/AgentSwitch.app", built: "2026-09-25T03:00:00Z", mark: "new")
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        XCTAssertThrowsError(try AppUpdate.swapIn(app: app, running: []), "the folder cannot be changed")
        XCTAssertEqual(mark("AgentSwitch.app"), "old")
    }

    func testASwapGivenUpOnMovesNothing() throws {
        let app = try bundle("AgentSwitch.app", built: "2026-09-25T01:00:00Z", mark: "old")
        _ = try bundle("next/AgentSwitch.app", built: "2026-09-25T03:00:00Z", mark: "new")
        let giveUp = GiveUp()
        giveUp.now()
        XCTAssertThrowsError(try AppUpdate.swapIn(app: app, running: [], proceed: { giveUp.proceed }))
        XCTAssertEqual(mark("AgentSwitch.app"), "old")
        XCTAssertEqual(mark("next/AgentSwitch.app"), "new")
    }

    func testASwapLeavesWhatElseIsInTheStagingFolder() throws {
        let app = try bundle("AgentSwitch.app", built: "2026-09-25T01:00:00Z", mark: "old")
        _ = try bundle("next/AgentSwitch.app", built: "2026-09-25T03:00:00Z", mark: "new")
        let kept = dir.appendingPathComponent("next/notes.txt")
        try "mine".write(to: kept, atomically: true, encoding: .utf8)
        try AppUpdate.swapIn(app: app, running: [])
        XCTAssertEqual(mark("AgentSwitch.app"), "new")
        XCTAssertEqual(try String(contentsOf: kept, encoding: .utf8), "mine")
        XCTAssertNil(mark("next/AgentSwitch.app"))
    }

    func testAStagingFolderWithOnlyFindersFileGoes() throws {
        let app = try bundle("AgentSwitch.app", built: "2026-09-25T01:00:00Z", mark: "old")
        _ = try bundle("next/AgentSwitch.app", built: "2026-09-25T03:00:00Z", mark: "new")
        try Data().write(to: dir.appendingPathComponent("next/.DS_Store"))
        try AppUpdate.swapIn(app: app, running: [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("next").path))
    }

    func testTheWayBackLeavesAnotherAppsFolderOfTheFailedName() throws {
        let app = try bundle("AgentSwitch.app", built: "2026-09-25T03:00:00Z", mark: "new")
        _ = try bundle(AppUpdate.previousName, built: "2026-09-25T01:00:00Z", mark: "old")
        let other = dir.appendingPathComponent(AppUpdate.failedName)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try "mine".write(to: other.appendingPathComponent("mark"), atomically: true, encoding: .utf8)
        let kept = try AppUpdate.swapBack(app: app)
        XCTAssertEqual(kept.lastPathComponent, "failed-AgentSwitch-2.app")
        XCTAssertEqual(mark("failed-AgentSwitch-2.app"), "new")
        XCTAssertEqual(mark(AppUpdate.failedName), "mine")
        XCTAssertEqual(mark("AgentSwitch.app"), "old")
    }

    func testAStagingFolderWithAFolderNamedLikeFindersFileStays() throws {
        let app = try bundle("AgentSwitch.app", built: "2026-09-25T01:00:00Z", mark: "old")
        _ = try bundle("next/AgentSwitch.app", built: "2026-09-25T03:00:00Z", mark: "new")
        let odd = dir.appendingPathComponent("next/.DS_Store/sub")
        try FileManager.default.createDirectory(at: odd, withIntermediateDirectories: true)
        try "mine".write(to: odd.appendingPathComponent("mark"), atomically: true, encoding: .utf8)
        try AppUpdate.swapIn(app: app, running: [])
        XCTAssertEqual(try String(contentsOf: odd.appendingPathComponent("mark"), encoding: .utf8), "mine")
    }

    func testTheWayBackKeepsAnOlderFailedCopy() throws {
        let app = try bundle("AgentSwitch.app", built: "2026-09-25T03:00:00Z", mark: "new")
        _ = try bundle(AppUpdate.previousName, built: "2026-09-25T01:00:00Z", mark: "old")
        _ = try bundle(AppUpdate.failedName, built: "2026-09-24T01:00:00Z", mark: "failed before")
        let kept = try AppUpdate.swapBack(app: app)
        XCTAssertEqual(kept.lastPathComponent, "failed-AgentSwitch-2.app")
        XCTAssertEqual(mark(AppUpdate.failedName), "failed before")
        XCTAssertEqual(mark("failed-AgentSwitch-2.app"), "new")
        XCTAssertEqual(mark("AgentSwitch.app"), "old")
    }

    func testAWayBackThatCannotPutBackEitherSaysWhereBothAre() throws {
        let app = try bundle("AgentSwitch.app", built: "2026-09-25T03:00:00Z", mark: "new")
        _ = try bundle(AppUpdate.previousName, built: "2026-09-25T01:00:00Z", mark: "old")
        // Given up on between the two moves, and the folder can no longer be changed: neither goes back.
        let asked = Asked(yesFor: 2)
        let folder = dir!
        XCTAssertThrowsError(try AppUpdate.swapBack(app: app, proceed: {
            let yes = asked.next()
            if !yes { try? FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path) }
            return yes
        })) { error in
            let said = error.localizedDescription
            XCTAssertTrue(said.contains(AppUpdate.failedName), said)
            XCTAssertTrue(said.contains(AppUpdate.previousName), said)
        }
        XCTAssertEqual(mark(AppUpdate.failedName), "new")
        XCTAssertEqual(mark(AppUpdate.previousName), "old")
    }

    func testTheWayBackGivenUpOnTouchesNothing() throws {
        let app = try bundle("AgentSwitch.app", built: "2026-09-25T03:00:00Z", mark: "new")
        _ = try bundle(AppUpdate.previousName, built: "2026-09-25T01:00:00Z", mark: "old")
        _ = try bundle(AppUpdate.failedName, built: "2026-09-24T01:00:00Z", mark: "failed before")
        let giveUp = GiveUp()
        giveUp.now()
        XCTAssertThrowsError(try AppUpdate.swapBack(app: app, proceed: { giveUp.proceed }))
        XCTAssertEqual(mark(AppUpdate.failedName), "failed before", "removed only once it goes on")
        XCTAssertEqual(mark("AgentSwitch.app"), "new")
        XCTAssertEqual(mark(AppUpdate.previousName), "old")
    }

    func testTheWayBackWithNothingToGoBackToLeavesTheApp() throws {
        let app = try bundle("AgentSwitch.app", built: "2026-09-25T03:00:00Z", mark: "new")
        XCTAssertThrowsError(try AppUpdate.swapBack(app: app))
        XCTAssertEqual(mark("AgentSwitch.app"), "new")
        XCTAssertNil(mark(AppUpdate.failedName))
    }

    func testTheWayBackThatCannotFinishPutsTheFailedOneBack() throws {
        let app = try bundle("AgentSwitch.app", built: "2026-09-25T03:00:00Z", mark: "new")
        _ = try bundle(AppUpdate.previousName, built: "2026-09-25T01:00:00Z", mark: "old")
        // Given up on between the two moves: the app's own one already moved aside.
        let asked = Asked(yesFor: 2)
        XCTAssertThrowsError(try AppUpdate.swapBack(app: app, proceed: { asked.next() }))
        XCTAssertEqual(asked.count, 3)
        XCTAssertEqual(mark("AgentSwitch.app"), "new", "the app's path is not left empty")
        XCTAssertEqual(mark(AppUpdate.previousName), "old")
        XCTAssertNil(mark(AppUpdate.failedName))
    }

    func testAStepThatDoesNotEndInTimeIsGivenUpOn() async {
        let answer = await AppUpdate.offMain(wait: 0.2) { Thread.sleep(forTimeInterval: 2) }
        guard case .timedOut = answer else { return XCTFail("\(answer)") }
    }

    func testTheFolderCheckPassesWhereTheAppMayWriteAndSaysWhyWhereItMayNot() async throws {
        let app = try bundle("AgentSwitch.app", built: "2026-09-25T01:00:00Z", mark: "old")
        _ = try bundle("next/AgentSwitch.app", built: "2026-09-25T03:00:00Z", mark: "new")
        let fine = await AppUpdate.folderAccessProblem(app: app, wait: 5)
        XCTAssertNil(fine)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        let blocked = await AppUpdate.folderAccessProblem(app: app, wait: 5)
        XCTAssertTrue(blocked?.contains("文件和文件夹") == true, blocked ?? "nil")
    }

    func testTheOutcomeIsWrittenForTheDaemon() throws {
        let data = AppUpdate.result(ok: false, reverted: true, from: "A", to: "B", reason: "没起来", at: Date(timeIntervalSince1970: 1))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["ok"] as? Bool, false)
        XCTAssertEqual(object["reverted"] as? Bool, true)
        XCTAssertEqual(object["from"] as? String, "A")
        XCTAssertEqual(object["reason"] as? String, "没起来")
        XCTAssertEqual(object["at"] as? Int, 1000)
    }

    func testTheDaemonLearnsWhichBundleItRunsFrom() {
        let runtime = RuntimeLayout(root: URL(fileURLWithPath: "/Apps/AgentSwitch.app/Contents/Resources/runtime"))
        XCTAssertEqual(runtime.appBundle?.path, "/Apps/AgentSwitch.app")
        XCTAssertNil(RuntimeLayout(root: URL(fileURLWithPath: "/dev/runtime")).appBundle, "a development runtime has no bundle to update")
    }

    // MARK: - H-6 bundle identity & code signature verification

    private func executableBundle(_ path: String, bundleID: String = AppUpdate.bundleIdentifier, mark: String, adhocSign: Bool) throws -> URL {
        let app = dir.appendingPathComponent(path)
        let macOS = app.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        let exe = macOS.appendingPathComponent("AgentSwitch")
        try "#!/bin/sh\necho \(mark)\n".write(to: exe, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
        let info = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleIdentifier": bundleID, "CFBundleExecutable": "AgentSwitch"],
            format: .xml, options: 0
        )
        try info.write(to: app.appendingPathComponent("Contents/Info.plist"))
        try mark.write(to: app.appendingPathComponent("Contents/Resources-mark"), atomically: true, encoding: .utf8)
        if adhocSign {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            p.arguments = ["--force", "--deep", "--sign", "-", "--identifier", bundleID, "--", app.path]
            try p.run()
            p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0, "codesign ad-hoc fixture failed")
        }
        return app
    }

    func testSwapRejectsWrongBundleIDAndSymlinkStagedBundle() throws {
        let app = try bundle("AgentSwitch.app", built: "2026-09-25T01:00:00Z", mark: "old")
        // Wrong CFBundleIdentifier in staged Info.plist
        let evil = dir.appendingPathComponent("next/AgentSwitch.app")
        try FileManager.default.createDirectory(at: evil.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        let info = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "com.evil.fake"], format: .xml, options: 0)
        try info.write(to: evil.appendingPathComponent("Contents/Info.plist"))
        XCTAssertThrowsError(try AppUpdate.swapIn(app: app, running: [])) { err in
            XCTAssertTrue(err.localizedDescription.contains("Bundle ID"), err.localizedDescription)
        }
        XCTAssertEqual(mark("AgentSwitch.app"), "old")

        // Symlink at next/AgentSwitch.app pointing to a valid bundle must also be rejected
        try FileManager.default.removeItem(at: evil)
        let target = try bundle("elsewhere/AgentSwitch.app", built: "2026-09-25T03:00:00Z", mark: "sym")
        try FileManager.default.createSymbolicLink(at: evil, withDestinationURL: target)
        XCTAssertThrowsError(try AppUpdate.swapIn(app: app, running: [])) { err in
            XCTAssertTrue(err.localizedDescription.contains("符号链接"), err.localizedDescription)
        }
        XCTAssertEqual(mark("AgentSwitch.app"), "old")

        // Symlink at next/ parent directory pointing to a valid folder must also be rejected
        let nextDir = dir.appendingPathComponent("next")
        try FileManager.default.removeItem(at: nextDir)
        try FileManager.default.createSymbolicLink(at: nextDir, withDestinationURL: dir.appendingPathComponent("elsewhere"))
        XCTAssertThrowsError(try AppUpdate.swapIn(app: app, running: [])) { err in
            XCTAssertTrue(err.localizedDescription.contains("符号链接"), err.localizedDescription)
        }
        XCTAssertEqual(mark("AgentSwitch.app"), "old")
    }

    func testRealCodesignAllowsMatchingAdhocAndRejectsUnsignedOrTampered() throws {
        let app = try executableBundle("AgentSwitch.app", mark: "old", adhocSign: true)

        // Signed app rejects unsigned staged bundle
        _ = try executableBundle("next/AgentSwitch.app", mark: "unsigned", adhocSign: false)
        XCTAssertThrowsError(try AppUpdate.swapIn(app: app, running: [])) { err in
            XCTAssertTrue(err.localizedDescription.contains("未签名"), err.localizedDescription)
        }

        // Signed app rejects tampered staged bundle (modified after signing -> codesign --verify --deep --strict fails)
        try FileManager.default.removeItem(at: dir.appendingPathComponent("next/AgentSwitch.app"))
        let tampered = try executableBundle("next/AgentSwitch.app", mark: "tampered", adhocSign: true)
        try "injected".write(to: tampered.appendingPathComponent("Contents/Resources-mark"), atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try AppUpdate.swapIn(app: app, running: [])) { err in
            XCTAssertTrue(err.localizedDescription.contains("签名校验未通过"), err.localizedDescription)
        }

        // Signed app accepts intact ad-hoc signed staged bundle with matching com.agentswitch.mac
        try FileManager.default.removeItem(at: tampered)
        _ = try executableBundle("next/AgentSwitch.app", mark: "new-valid", adhocSign: true)
        try AppUpdate.swapIn(app: app, running: [])
        XCTAssertEqual(try String(contentsOf: app.appendingPathComponent("Contents/Resources-mark"), encoding: .utf8), "new-valid")
    }

    func testTeamIdentifierPolicyEnforcesExactMatchAndFailsClosed() throws {
        let app = try bundle("AgentSwitch.app", built: "2026-09-25T01:00:00Z", mark: "old")
        let staged = try bundle("next/AgentSwitch.app", built: "2026-09-25T03:00:00Z", mark: "new")
        let appPath = app.path
        let stagedPath = staged.path

        let teamA = AppUpdate.BundleSignature(identifier: AppUpdate.bundleIdentifier, teamIdentifier: "TEAMAAAAAA", adhoc: false)
        let teamB = AppUpdate.BundleSignature(identifier: AppUpdate.bundleIdentifier, teamIdentifier: "TEAMBBBBBB", adhoc: false)
        let adhoc = AppUpdate.BundleSignature(identifier: AppUpdate.bundleIdentifier, teamIdentifier: nil, adhoc: true)
        let noTeam = AppUpdate.BundleSignature(identifier: AppUpdate.bundleIdentifier, teamIdentifier: nil, adhoc: false)
        let wrongID = AppUpdate.BundleSignature(identifier: "com.evil.other", teamIdentifier: "TEAMAAAAAA", adhoc: false)

        func makeVerifier(cur: AppUpdate.SignatureStatus, next: AppUpdate.SignatureStatus, verifyErr: String? = nil) -> AppUpdate.CodeSignVerifier {
            AppUpdate.CodeSignVerifier(
                inspect: { url in
                    if url.path == appPath { return cur }
                    if url.path == stagedPath { return next }
                    return .error("unexpected path \(url.path)")
                },
                verifyDeepStrict: { _ in verifyErr }
            )
        }

        // Different TeamIdentifier -> rejected
        XCTAssertNotNil(AppUpdate.stagedProblem(nextTo: app, verifier: makeVerifier(cur: .signed(teamA), next: .signed(teamB))))
        // Non-adhoc without TeamIdentifier on both sides must not match nil == nil -> rejected
        XCTAssertNotNil(AppUpdate.stagedProblem(nextTo: app, verifier: makeVerifier(cur: .signed(noTeam), next: .signed(noTeam))))
        // Downgrade from real TeamIdentifier to ad-hoc -> rejected
        XCTAssertNotNil(AppUpdate.stagedProblem(nextTo: app, verifier: makeVerifier(cur: .signed(teamA), next: .signed(adhoc))))
        // Downgrade from real TeamIdentifier to unsigned -> rejected
        XCTAssertNotNil(AppUpdate.stagedProblem(nextTo: app, verifier: makeVerifier(cur: .signed(teamA), next: .unsigned)))
        // Signed Identifier mismatch despite Info.plist matching -> rejected
        XCTAssertNotNil(AppUpdate.stagedProblem(nextTo: app, verifier: makeVerifier(cur: .signed(teamA), next: .signed(wrongID))))
        // Deep strict verify failure -> rejected
        XCTAssertNotNil(AppUpdate.stagedProblem(nextTo: app, verifier: makeVerifier(cur: .signed(teamA), next: .signed(teamA), verifyErr: "a sealed resource is missing or invalid")))
        // Codesign tool error on current or staged -> fail closed
        XCTAssertNotNil(AppUpdate.stagedProblem(nextTo: app, verifier: makeVerifier(cur: .error("boom"), next: .signed(teamA))))
        XCTAssertNotNil(AppUpdate.stagedProblem(nextTo: app, verifier: makeVerifier(cur: .signed(teamA), next: .error("boom"))))
        // Matching TeamIdentifier + clean verify -> allowed, swapIn succeeds
        let okVerifier = makeVerifier(cur: .signed(teamA), next: .signed(teamA))
        XCTAssertNil(AppUpdate.stagedProblem(nextTo: app, verifier: okVerifier))
        try AppUpdate.swapIn(app: app, running: [], verifier: okVerifier)
        XCTAssertEqual(mark("AgentSwitch.app"), "new")
    }

    func testParseCodesignDisplayHandlesDeveloperIDAdhocUnsignedAndErrors() {
        let devID = """
        Executable=/Applications/AgentSwitch.app/Contents/MacOS/AgentSwitch
        Identifier=com.agentswitch.mac
        TeamIdentifier=ABC1234567
        Authority=Developer ID Application: Example (ABC1234567)
        """
        XCTAssertEqual(
            AppUpdate.parseCodesignDisplay(status: 0, output: devID),
            .signed(.init(identifier: "com.agentswitch.mac", teamIdentifier: "ABC1234567", adhoc: false))
        )

        let adhocOut = """
        Identifier=com.agentswitch.mac
        Signature=adhoc
        TeamIdentifier=not set
        """
        XCTAssertEqual(
            AppUpdate.parseCodesignDisplay(status: 0, output: adhocOut),
            .signed(.init(identifier: "com.agentswitch.mac", teamIdentifier: nil, adhoc: true))
        )

        XCTAssertEqual(
            AppUpdate.parseCodesignDisplay(status: 1, output: "/tmp/Test.app: code object is not signed at all\n"),
            .unsigned
        )

        if case .error(let msg) = AppUpdate.parseCodesignDisplay(status: 1, output: "No such file or directory") {
            XCTAssertTrue(msg.contains("No such file"))
        } else {
            XCTFail("unexpected error output must fail closed as .error")
        }
    }
}

/// A `proceed` that says yes the first `yesFor` times it is asked, then no.
private final class Asked: @unchecked Sendable {
    private let lock = NSLock()
    private let yesFor: Int
    private(set) var count = 0

    init(yesFor: Int) { self.yesFor = yesFor }

    func next() -> Bool {
        lock.lock(); defer { lock.unlock() }
        count += 1
        return count <= yesFor
    }
}
