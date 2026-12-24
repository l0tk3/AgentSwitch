import Darwin
import Foundation
import XCTest
@testable import AgentSwitchMacCore

/// Unit tests for `PtySpawnerService` (#5471): pure planning, secure binary/token/directory operations,
/// and launchctl lifecycle state machine. Every test uses isolated temp homes and a fake command executor,
/// never touching the real `~/Library/LaunchAgents` or invoking real `/bin/launchctl`.
final class PtySpawnerServiceTests: XCTestCase {
    private final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: T
        init(_ value: T) { self.value = value }
        func get() -> T { lock.withLock { value } }
        func set(_ next: T) { lock.withLock { value = next } }
        func mutate(_ body: (inout T) -> Void) { lock.withLock { body(&value) } }
    }

    private func makePaths(root: URL, customHome: URL? = nil) -> AppPaths {
        let userHome = root.appendingPathComponent("home")
        let asHome = customHome ?? userHome.appendingPathComponent("Library/Application Support/AgentSwitch")
        return AppPaths(
            userHome: userHome,
            agentswitchHome: asHome,
            gateHome: userHome.appendingPathComponent(".secret-gate"),
            logsDir: userHome.appendingPathComponent("Library/Logs/AgentSwitch"),
            runtime: RuntimeLayout(root: root.appendingPathComponent("AgentSwitch.app/Contents/Resources/runtime"))
        )
    }

    func testLabelForDefaultAndCustomHome() {
        let userHome = URL(fileURLWithPath: "/Users/alice")
        let defaultPaths = AppPaths(
            userHome: userHome,
            agentswitchHome: userHome.appendingPathComponent("Library/Application Support/AgentSwitch"),
            gateHome: userHome.appendingPathComponent(".secret-gate"),
            logsDir: userHome.appendingPathComponent("Library/Logs/AgentSwitch"),
            runtime: RuntimeLayout(root: URL(fileURLWithPath: "/Applications/AgentSwitch.app/Contents/Resources/runtime"))
        )
        XCTAssertEqual(PtySpawnerService.label(paths: defaultPaths), "com.agentswitch.pty-spawner")
        XCTAssertEqual(
            PtySpawnerService.plistURL(paths: defaultPaths).path,
            "/Users/alice/Library/LaunchAgents/com.agentswitch.pty-spawner.plist"
        )

        // Trailing slash on default home still maps to the default label.
        let trailingPaths = AppPaths(
            userHome: userHome,
            agentswitchHome: URL(fileURLWithPath: "/Users/alice/Library/Application Support/AgentSwitch/"),
            gateHome: defaultPaths.gateHome,
            logsDir: defaultPaths.logsDir,
            runtime: defaultPaths.runtime
        )
        XCTAssertEqual(PtySpawnerService.label(paths: trailingPaths), "com.agentswitch.pty-spawner")

        // Custom AGENTSWITCH_HOME gets a deterministic 12-hex-char suffix.
        let customA = AppPaths(
            userHome: userHome,
            agentswitchHome: URL(fileURLWithPath: "/Users/alice/dev-home-a"),
            gateHome: defaultPaths.gateHome,
            logsDir: defaultPaths.logsDir,
            runtime: defaultPaths.runtime
        )
        let customB = AppPaths(
            userHome: userHome,
            agentswitchHome: URL(fileURLWithPath: "/Users/alice/dev-home-b"),
            gateHome: defaultPaths.gateHome,
            logsDir: defaultPaths.logsDir,
            runtime: defaultPaths.runtime
        )
        let labelA = PtySpawnerService.label(paths: customA)
        let labelB = PtySpawnerService.label(paths: customB)
        XCTAssertTrue(labelA.hasPrefix("com.agentswitch.pty-spawner."))
        XCTAssertEqual(labelA.count, "com.agentswitch.pty-spawner.".count + 12)
        XCTAssertEqual(labelA, PtySpawnerService.label(paths: customA))
        XCTAssertNotEqual(labelA, labelB)
    }

    func testSocketPathShortAndFallbackOver100Bytes() {
        let shortPaths = AppPaths(
            userHome: URL(fileURLWithPath: "/Users/u"),
            agentswitchHome: URL(fileURLWithPath: "/Users/u/Library/Application Support/AgentSwitch"),
            gateHome: URL(fileURLWithPath: "/Users/u/.secret-gate"),
            logsDir: URL(fileURLWithPath: "/Users/u/Library/Logs/AgentSwitch"),
            runtime: RuntimeLayout(root: URL(fileURLWithPath: "/A.app/Contents/Resources/runtime"))
        )
        let shortSocket = PtySpawnerService.socketPath(paths: shortPaths, uid: 501)
        XCTAssertEqual(shortSocket, "/Users/u/Library/Application Support/AgentSwitch/run/pty-spawner.sock")
        XCTAssertLessThanOrEqual(shortSocket.utf8.count, 100)

        let longHome = URL(fileURLWithPath: "/Users/a-very-long-mac-username-for-testing-sun-path-limits/Library/Application Support/AgentSwitch")
        let longPaths = AppPaths(
            userHome: URL(fileURLWithPath: "/Users/a-very-long-mac-username-for-testing-sun-path-limits"),
            agentswitchHome: longHome,
            gateHome: URL(fileURLWithPath: "/tmp/gate"),
            logsDir: URL(fileURLWithPath: "/tmp/logs"),
            runtime: RuntimeLayout(root: URL(fileURLWithPath: "/A.app/Contents/Resources/runtime"))
        )
        XCTAssertGreaterThan(longPaths.runDir.appendingPathComponent("pty-spawner.sock").path.utf8.count, 100)
        let fallback = PtySpawnerService.socketPath(paths: longPaths, uid: 501)
        XCTAssertTrue(fallback.hasPrefix("/tmp/as-spawner-501-"), fallback)
        XCTAssertTrue(fallback.hasSuffix("/s.sock"), fallback)
        XCTAssertLessThanOrEqual(fallback.utf8.count, 100)
        // Hash segment is 8 lowercase hex chars.
        let dirName = URL(fileURLWithPath: fallback).deletingLastPathComponent().lastPathComponent
        let hashPart = String(dirName.dropFirst("as-spawner-501-".count))
        XCTAssertEqual(hashPart.count, 8)
        XCTAssertTrue(hashPart.allSatisfy { ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f") })
    }

    func testPlistXMLMatchesContractAndOmitsAssociatedBundleIdentifiers() throws {
        let userHome = URL(fileURLWithPath: "/Users/u")
        let paths = AppPaths(
            userHome: userHome,
            agentswitchHome: userHome.appendingPathComponent("Library/Application Support/AgentSwitch"),
            gateHome: userHome.appendingPathComponent(".secret-gate"),
            logsDir: userHome.appendingPathComponent("Library/Logs/AgentSwitch"),
            runtime: RuntimeLayout(root: URL(fileURLWithPath: "/A.app/Contents/Resources/runtime"))
        )
        let data = try PtySpawnerService.plistData(paths: paths, uid: 501)
        let xmlText = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(xmlText.contains("AssociatedBundleIdentifiers"), "must never associate with AgentSwitch.app bundle")

        let decoded = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any]
        )
        XCTAssertEqual(decoded["Label"] as? String, "com.agentswitch.pty-spawner")
        XCTAssertEqual(decoded["ProgramArguments"] as? [String], [
            "/Users/u/Library/Application Support/AgentSwitch/bin/pty-hold",
            "--spawner",
            "/Users/u/Library/Application Support/AgentSwitch/run/pty-spawner.sock",
            "/Users/u/Library/Application Support/AgentSwitch/run/pty-spawner.token",
        ])
        XCTAssertEqual(decoded["RunAtLoad"] as? Bool, true)
        XCTAssertEqual(decoded["KeepAlive"] as? Bool, true)
        XCTAssertEqual(decoded["ProcessType"] as? String, "Interactive")
        XCTAssertEqual(decoded["AbandonProcessGroup"] as? Bool, true)
        XCTAssertEqual(decoded["StandardErrorPath"] as? String, "/Users/u/Library/Logs/AgentSwitch/pty-spawner.log")
        XCTAssertNil(decoded["AssociatedBundleIdentifiers"])
    }

    func testAtomicBinarySyncAndTokenFile0600InTempDir() throws {
        let root = TestSupport.tempDir("spawner-sync")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = makePaths(root: root)

        let bundled = paths.runtime.ptyHold
        try FileManager.default.createDirectory(at: bundled.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\necho v1\n".utf8).write(to: bundled)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bundled.path)

        // First sync copies via /usr/bin/ditto and atomic rename.
        XCTAssertTrue(try PtySpawnerService.syncBinary(from: bundled, to: paths.stablePtyHold))
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: paths.stablePtyHold.path))
        XCTAssertEqual(try Data(contentsOf: paths.stablePtyHold), try Data(contentsOf: bundled))
        var binDirStat = stat()
        XCTAssertEqual(lstat(paths.binDir.path, &binDirStat), 0)
        XCTAssertEqual(binDirStat.st_mode & 0o777, 0o700)

        // Identical binary skips copy (preserves inode).
        var firstStat = stat()
        XCTAssertEqual(lstat(paths.stablePtyHold.path, &firstStat), 0)
        XCTAssertFalse(try PtySpawnerService.syncBinary(from: bundled, to: paths.stablePtyHold))
        var secondStat = stat()
        XCTAssertEqual(lstat(paths.stablePtyHold.path, &secondStat), 0)
        XCTAssertEqual(firstStat.st_ino, secondStat.st_ino)

        // Updated bundled binary replaces destination atomically (new inode, new bytes).
        try Data("#!/bin/sh\necho v2-updated\n".utf8).write(to: bundled)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bundled.path)
        XCTAssertTrue(try PtySpawnerService.syncBinary(from: bundled, to: paths.stablePtyHold))
        XCTAssertEqual(try Data(contentsOf: paths.stablePtyHold), Data("#!/bin/sh\necho v2-updated\n".utf8))
        let binEntries = try FileManager.default.contentsOfDirectory(atPath: paths.binDir.path)
        XCTAssertEqual(binEntries, ["pty-hold"], "no leftover temp siblings after atomic rename")

        // Token file: 64 lowercase hex chars, 0600 permissions, preserved on repeat call.
        XCTAssertTrue(try PtySpawnerService.ensureTokenFile(at: paths.ptySpawnerTokenFile))
        let token = try String(contentsOf: paths.ptySpawnerTokenFile, encoding: .utf8)
        XCTAssertEqual(token.count, 64)
        XCTAssertTrue(token.allSatisfy { ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f") })
        var tokStat = stat()
        XCTAssertEqual(lstat(paths.ptySpawnerTokenFile.path, &tokStat), 0)
        XCTAssertEqual(tokStat.st_mode & 0o777, 0o600)
        XCTAssertFalse(try PtySpawnerService.ensureTokenFile(at: paths.ptySpawnerTokenFile), "valid token is reused")
        XCTAssertEqual(try String(contentsOf: paths.ptySpawnerTokenFile, encoding: .utf8), token)

        // Corrupted/empty token is regenerated cleanly with 0600.
        try Data("short".utf8).write(to: paths.ptySpawnerTokenFile)
        XCTAssertTrue(try PtySpawnerService.ensureTokenFile(at: paths.ptySpawnerTokenFile))
        let regenerated = try String(contentsOf: paths.ptySpawnerTokenFile, encoding: .utf8)
        XCTAssertEqual(regenerated.count, 64)
        XCTAssertNotEqual(regenerated, "short")
    }

    func testEnsureSecureDirectoryRejectsSymlink() throws {
        let root = TestSupport.tempDir("spawner-secdir")
        defer { try? FileManager.default.removeItem(at: root) }
        let realTarget = root.appendingPathComponent("real")
        try FileManager.default.createDirectory(at: realTarget, withIntermediateDirectories: true)
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: realTarget)

        XCTAssertThrowsError(try PtySpawnerService.ensureSecureDirectory(at: link)) { error in
            guard case PtySpawnerService.SyncError.invalidDirectory = error else {
                return XCTFail("expected invalidDirectory, got \(error)")
            }
        }
    }

    func testLifecycleBootstrapNoOpReloadAndStopWithFakeExecutor() throws {
        let root = TestSupport.tempDir("spawner-life")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = makePaths(root: root)

        // Missing bundled binary -> returns nil without invoking launchctl.
        let calls = Box<[String]>([])
        let noopExec: PtySpawnerService.CommandExecutor = { exe, args, _ in
            calls.mutate { $0.append("\(exe.lastPathComponent) \(args.joined(separator: " "))") }
            return CommandResult(status: 0, stdout: Data(), stderr: Data(), timedOut: false)
        }
        XCTAssertNil(PtySpawnerService.ensureRunningSync(paths: paths, uid: geteuid(), executor: noopExec, probeSocket: { _ in false }, pollInterval: 0, waitAttempts: 1))
        XCTAssertTrue(calls.get().isEmpty)

        // Provision bundled pty-hold.
        let bundled = paths.runtime.ptyHold
        try FileManager.default.createDirectory(at: bundled.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\necho v1\n".utf8).write(to: bundled)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bundled.path)

        // prepareBinaryOnly copies pty-hold without creating any LaunchAgent plist.
        let prepared = PtySpawnerService.prepareBinaryOnlySync(paths: paths)
        XCTAssertEqual(prepared, paths.stablePtyHold)
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: paths.stablePtyHold.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: PtySpawnerService.plistURL(paths: paths).path))

        let loaded = Box<Bool>(false)
        let failBootstrap = Box<Bool>(false)
        let fakeExec: PtySpawnerService.CommandExecutor = { exe, args, timeout in
            if exe.path == "/usr/bin/ditto" {
                return try ProcessRunner.runBlocking(exe, args, timeout: timeout)
            }
            calls.mutate { $0.append(args.joined(separator: " ")) }
            switch args.first {
            case "print":
                return CommandResult(status: loaded.get() ? 0 : 113, stdout: Data(), stderr: Data(), timedOut: false)
            case "bootstrap":
                if failBootstrap.get() {
                    return CommandResult(status: 5, stdout: Data(), stderr: Data("bootstrap denied".utf8), timedOut: false)
                }
                loaded.set(true)
                return CommandResult(status: 0, stdout: Data(), stderr: Data(), timedOut: false)
            case "bootout":
                loaded.set(false)
                return CommandResult(status: 0, stdout: Data(), stderr: Data(), timedOut: false)
            default:
                return CommandResult(status: 0, stdout: Data(), stderr: Data(), timedOut: false)
            }
        }

        // 0. Bootstrap failure -> returns nil so daemon falls back to direct spawn.
        failBootstrap.set(true)
        XCTAssertNil(PtySpawnerService.ensureRunningSync(paths: paths, uid: geteuid(), executor: fakeExec, probeSocket: { _ in false }, pollInterval: 0, waitAttempts: 1))
        failBootstrap.set(false)
        calls.set([])

        // 1. Initial start: writes plist & bootstraps.
        let ep1 = PtySpawnerService.ensureRunningSync(paths: paths, uid: geteuid(), executor: fakeExec, probeSocket: { _ in true }, pollInterval: 0, waitAttempts: 1)
        XCTAssertNotNil(ep1)
        XCTAssertEqual(ep1?.tokenFile, paths.ptySpawnerTokenFile.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: PtySpawnerService.plistURL(paths: paths).path))
        XCTAssertTrue(calls.get().contains(where: { $0.hasPrefix("bootstrap gui/") }))

        // 2. Second call while loaded, unchanged, socket alive: no bootout/bootstrap!
        calls.set([])
        let ep2 = PtySpawnerService.ensureRunningSync(paths: paths, uid: geteuid(), executor: fakeExec, probeSocket: { _ in true }, pollInterval: 0, waitAttempts: 1)
        XCTAssertEqual(ep2, ep1)
        XCTAssertEqual(calls.get().count, 1)
        XCTAssertTrue(calls.get()[0].hasPrefix("print gui/"))

        // 3. Binary updated: bootout + bootstrap.
        calls.set([])
        try Data("#!/bin/sh\necho v2\n".utf8).write(to: bundled)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bundled.path)
        let ep3 = PtySpawnerService.ensureRunningSync(paths: paths, uid: geteuid(), executor: fakeExec, probeSocket: { _ in true }, pollInterval: 0, waitAttempts: 1)
        XCTAssertEqual(ep3, ep1)
        XCTAssertTrue(calls.get().contains(where: { $0.hasPrefix("bootout gui/") }))
        XCTAssertTrue(calls.get().contains(where: { $0.hasPrefix("bootstrap gui/") }))

        // 4. Stop and remove: bootout + removes plist, keeps bin/pty-hold.
        calls.set([])
        PtySpawnerService.stopAndRemoveSync(paths: paths, uid: geteuid(), executor: fakeExec)
        XCTAssertTrue(calls.get().contains(where: { $0.hasPrefix("bootout gui/") }))
        XCTAssertFalse(FileManager.default.fileExists(atPath: PtySpawnerService.plistURL(paths: paths).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.stablePtyHold.path), "keeps bin/pty-hold to preserve Full Disk Access")
    }
}
