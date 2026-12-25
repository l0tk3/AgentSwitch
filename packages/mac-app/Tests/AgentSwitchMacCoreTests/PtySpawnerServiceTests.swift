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

    // MARK: - #5496 AgentSwitch Keeper.app bundle & probe-fda

    private func writeBundledKeeper(at bundle: URL, binaryBody: String = "#!/bin/sh\necho keeper-v1\n", version: String = "1.5.44") throws {
        let fm = FileManager.default
        let macos = bundle.appendingPathComponent("Contents/MacOS")
        let resources = bundle.appendingPathComponent("Contents/Resources")
        try fm.createDirectory(at: macos, withIntermediateDirectories: true)
        try fm.createDirectory(at: resources, withIntermediateDirectories: true)
        let exe = macos.appendingPathComponent("pty-hold")
        try Data(binaryBody.utf8).write(to: exe)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
          <key>CFBundleIdentifier</key><string>com.agentswitch.keeper</string>
          <key>CFBundleExecutable</key><string>pty-hold</string>
          <key>CFBundleShortVersionString</key><string>\(version)</string>
          <key>LSBackgroundOnly</key><true/>
        </dict></plist>
        """
        try Data(plist.utf8).write(to: bundle.appendingPathComponent("Contents/Info.plist"))
        try Data("ICNS".utf8).write(to: resources.appendingPathComponent("AppIcon.icns"))
    }

    func testKeeperBundleSyncAtomicSwapRejectsSymlinkAndRemovesLegacyBinary() throws {
        let root = TestSupport.tempDir("keeper-sync")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = makePaths(root: root)
        let bundledKeeper = try XCTUnwrap(paths.runtime.keeperApp)

        // Before bundled Keeper exists: falls back to bare bin/pty-hold.
        XCTAssertFalse(PtySpawnerService.hasBundledKeeper(paths: paths))
        XCTAssertEqual(PtySpawnerService.spawnerExecutableURL(paths: paths), paths.stablePtyHold)
        XCTAssertEqual(PtySpawnerService.revealTargetURL(paths: paths), paths.stablePtyHold)
        let fallbackPlist = PtySpawnerService.plistDictionary(paths: paths, uid: 501)
        XCTAssertEqual((fallbackPlist["ProgramArguments"] as? [String])?.first, paths.stablePtyHold.path)
        XCTAssertNil(fallbackPlist["AssociatedBundleIdentifiers"])

        // Create bundled Keeper.app inside AgentSwitch.app/Contents/Helpers/.
        try writeBundledKeeper(at: bundledKeeper, binaryBody: "#!/bin/sh\necho v1\n", version: "1.5.44")
        XCTAssertTrue(PtySpawnerService.hasBundledKeeper(paths: paths))
        XCTAssertEqual(PtySpawnerService.spawnerExecutableURL(paths: paths), paths.stableKeeperExecutable)
        XCTAssertEqual(PtySpawnerService.revealTargetURL(paths: paths), paths.stableKeeperApp)

        let keeperPlist = PtySpawnerService.plistDictionary(paths: paths, uid: 501)
        XCTAssertEqual((keeperPlist["ProgramArguments"] as? [String])?.first, paths.stableKeeperExecutable.path)
        XCTAssertEqual(keeperPlist["ProcessType"] as? String, "Interactive")
        XCTAssertEqual(keeperPlist["AbandonProcessGroup"] as? Bool, true)
        XCTAssertNil(keeperPlist["AssociatedBundleIdentifiers"])

        // Plant a legacy v1.5.43 bare `bin/pty-hold` file that should be cleaned up on Keeper sync.
        try FileManager.default.createDirectory(at: paths.binDir, withIntermediateDirectories: true)
        try Data("#!/bin/sh\necho legacy\n".utf8).write(to: paths.stablePtyHold)

        let registered = Box<[URL]>([])
        let fakeRegister: PtySpawnerService.BundleRegistrar = { url in
            registered.mutate { $0.append(url) }
        }

        // 1. Initial sync creates Keeper.app, calls injected register hook, and removes legacy bare pty-hold.
        XCTAssertTrue(try PtySpawnerService.syncKeeperApp(from: bundledKeeper, to: paths.stableKeeperApp, register: fakeRegister))
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: paths.stableKeeperExecutable.path))
        XCTAssertEqual(registered.get().map(\.path), [paths.stableKeeperApp.standardizedFileURL.path])
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.stablePtyHold.path), "legacy bare pty-hold removed")

        // 2. Repeat sync with identical bundle skips copy and does not re-register.
        registered.set([])
        XCTAssertFalse(try PtySpawnerService.syncKeeperApp(from: bundledKeeper, to: paths.stableKeeperApp, register: fakeRegister))
        XCTAssertTrue(registered.get().isEmpty)

        // 3. Updated bundle swaps atomically (RENAME_SWAP), updates contents, cleans temp, and re-registers.
        try writeBundledKeeper(at: bundledKeeper, binaryBody: "#!/bin/sh\necho v2-swapped\n", version: "1.5.45")
        XCTAssertTrue(try PtySpawnerService.syncKeeperApp(from: bundledKeeper, to: paths.stableKeeperApp, register: fakeRegister))
        XCTAssertEqual(try Data(contentsOf: paths.stableKeeperExecutable), Data("#!/bin/sh\necho v2-swapped\n".utf8))
        XCTAssertEqual(registered.get().map(\.path), [paths.stableKeeperApp.standardizedFileURL.path])
        let binEntries = try FileManager.default.contentsOfDirectory(atPath: paths.binDir.path)
        XCTAssertEqual(binEntries, ["AgentSwitch Keeper.app"], "no leftover swap temp directories")

        // 4. Reject symlink destination (never follow symlinks on sync).
        let decoy = root.appendingPathComponent("decoy-dir")
        try FileManager.default.createDirectory(at: decoy, withIntermediateDirectories: true)
        let symlinkDst = root.appendingPathComponent("symlink-bin/AgentSwitch Keeper.app")
        try FileManager.default.createDirectory(at: symlinkDst.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: symlinkDst, withDestinationURL: decoy)
        XCTAssertThrowsError(try PtySpawnerService.syncKeeperApp(from: bundledKeeper, to: symlinkDst, register: fakeRegister)) { error in
            guard case PtySpawnerService.SyncError.invalidDirectory = error else {
                return XCTFail("expected invalidDirectory for symlink destination, got \(error)")
            }
        }
    }

    func testRequestFolderAccessReloadsOnBundleChangeAndAlwaysRegisters() throws {
        let root = TestSupport.tempDir("keeper-folder-life")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = makePaths(root: root)
        let bundledKeeper = try XCTUnwrap(paths.runtime.keeperApp)
        try writeBundledKeeper(at: bundledKeeper, binaryBody: "#!/bin/sh\necho v1\n")

        XCTAssertEqual(PtySpawnerService.ProtectedFolder.allCases.map(\.label), ["Desktop", "Documents", "Downloads"])
        XCTAssertEqual(PtySpawnerService.filesAndFoldersURL.absoluteString, "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders")

        let calls = Box<[String]>([])
        let registered = Box<Int>(0)
        let loaded = Box<Bool>(false)
        let fakeExec: PtySpawnerService.CommandExecutor = { exe, args, timeout in
            if exe.path == "/usr/bin/ditto" { return try ProcessRunner.runBlocking(exe, args, timeout: timeout) }
            calls.mutate { $0.append(args.joined(separator: " ")) }
            switch args.first {
            case "print": return CommandResult(status: loaded.get() ? 0 : 113, stdout: Data(), stderr: Data(), timedOut: false)
            case "bootstrap": loaded.set(true); return CommandResult(status: 0, stdout: Data(), stderr: Data(), timedOut: false)
            case "bootout": loaded.set(false); return CommandResult(status: 0, stdout: Data(), stderr: Data(), timedOut: false)
            default: return CommandResult(status: 0, stdout: Data(), stderr: Data(), timedOut: false)
            }
        }
        let fakeRegister: PtySpawnerService.BundleRegistrar = { _ in registered.mutate { $0 += 1 } }

        // First run: installs bundle, registers, bootstraps, probes Desktop.
        let s1 = PtySpawnerService.requestFolderAccessSync(
            .desktop, paths: paths, uid: geteuid(), executor: fakeExec, register: fakeRegister,
            probeSocket: { _ in true }, probeFolder: { folder, _, _ in
                XCTAssertEqual(folder, .desktop)
                return .denied
            },
            pollInterval: 0, waitAttempts: 1
        )
        XCTAssertEqual(s1, .denied)
        XCTAssertEqual(registered.get(), 1)
        XCTAssertTrue(calls.get().contains(where: { $0.hasPrefix("bootstrap gui/") }))

        // Second run unchanged: refreshes LaunchServices registration, does not reload launchd.
        calls.set([])
        registered.set(0)
        let s2 = PtySpawnerService.requestFolderAccessSync(
            .documents, paths: paths, uid: geteuid(), executor: fakeExec, register: fakeRegister,
            probeSocket: { _ in true }, probeFolder: { folder, _, _ in
                XCTAssertEqual(folder, .documents)
                return .granted
            },
            pollInterval: 0, waitAttempts: 1
        )
        XCTAssertEqual(s2, .granted)
        XCTAssertEqual(registered.get(), 1, "refreshes LSRegisterURL even when unchanged")
        XCTAssertFalse(calls.get().contains(where: { $0.hasPrefix("bootout") }))

        // Third run after bundle update: swaps AND reloads launchd spawner before probing.
        calls.set([])
        registered.set(0)
        try writeBundledKeeper(at: bundledKeeper, binaryBody: "#!/bin/sh\necho v2\n", version: "1.5.45")
        let s3 = PtySpawnerService.requestFolderAccessSync(
            .downloads, paths: paths, uid: geteuid(), executor: fakeExec, register: fakeRegister,
            probeSocket: { _ in true }, probeFolder: { folder, _, _ in
                XCTAssertEqual(folder, .downloads)
                return .granted
            },
            pollInterval: 0, waitAttempts: 1
        )
        XCTAssertEqual(s3, .granted)
        XCTAssertEqual(registered.get(), 1)
        XCTAssertTrue(calls.get().contains(where: { $0.hasPrefix("bootout gui/") }))
        XCTAssertTrue(calls.get().contains(where: { $0.hasPrefix("bootstrap gui/") }))

        // stopAndRemove preserves AgentSwitch Keeper.app on disk.
        PtySpawnerService.stopAndRemoveSync(paths: paths, uid: geteuid(), executor: fakeExec)
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.stableKeeperExecutable.path))
    }

    func testProbeSocketFolderRoundTripAndWireFormat() throws {
        // Use a short /tmp path so the test socket always fits sun_path.
        let sockDir = URL(fileURLWithPath: "/tmp/as-fld-test-\(getpid())-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: sockDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: sockDir) }
        let sockPath = sockDir.appendingPathComponent("s.sock").path
        let tokenFile = sockDir.appendingPathComponent("pty-spawner.token")
        try PtySpawnerService.ensureTokenFile(at: tokenFile)
        let expectedToken = try String(contentsOf: tokenFile, encoding: .utf8)

        // Unavailable when no socket is listening.
        XCTAssertEqual(PtySpawnerService.probeSocketFolder(.desktop, socketPath: sockPath, tokenFile: tokenFile, timeout: 0.5), .unavailable)

        func runMockRoundTrip(folder: PtySpawnerService.ProtectedFolder, reply: String) throws -> (PtySpawnerService.FolderAccessStatus, Data) {
            try? FileManager.default.removeItem(atPath: sockPath)
            let lfd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            XCTAssertGreaterThanOrEqual(lfd, 0)
            defer { Darwin.close(lfd); try? FileManager.default.removeItem(atPath: sockPath) }

            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(sockPath.utf8)
            withUnsafeMutableBytes(of: &addr.sun_path) { raw in
                for (i, b) in bytes.enumerated() { raw[i] = b }
                raw[bytes.count] = 0
            }
            let bindRes = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.bind(lfd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            XCTAssertEqual(bindRes, 0)
            XCTAssertEqual(Darwin.listen(lfd, 4), 0)

            let received = Box<Data>(Data())
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                defer { done.signal() }
                let cfd = Darwin.accept(lfd, nil, nil)
                guard cfd >= 0 else { return }
                defer { Darwin.close(cfd) }
                var hdr = [UInt8](repeating: 0, count: 4)
                var got = 0
                while got < 4 {
                    let n = hdr.withUnsafeMutableBytes { Darwin.read(cfd, $0.baseAddress!.advanced(by: got), 4 - got) }
                    if n <= 0 { return }
                    got += n
                }
                let payloadLen = Int(UInt32(hdr[0]) << 24 | UInt32(hdr[1]) << 16 | UInt32(hdr[2]) << 8 | UInt32(hdr[3]))
                var body = [UInt8](repeating: 0, count: payloadLen)
                var bodyGot = 0
                while bodyGot < payloadLen {
                    let n = body.withUnsafeMutableBytes { Darwin.read(cfd, $0.baseAddress!.advanced(by: bodyGot), payloadLen - bodyGot) }
                    if n <= 0 { return }
                    bodyGot += n
                }
                received.set(Data(hdr + body))
                let replyBytes = Array(reply.utf8)
                _ = replyBytes.withUnsafeBytes { Darwin.write(cfd, $0.baseAddress!, replyBytes.count) }
            }

            let status = PtySpawnerService.probeSocketFolder(folder, socketPath: sockPath, tokenFile: tokenFile, timeout: 2.0)
            XCTAssertEqual(done.wait(timeout: .now() + 2), .success)
            return (status, received.get())
        }

        for folder in PtySpawnerService.ProtectedFolder.allCases {
            let (granted, frame) = try runMockRoundTrip(folder: folder, reply: "folder granted\n")
            XCTAssertEqual(granted, .granted)
            let expectedPayload = Data((expectedToken + "\0probe-folder:\(folder.rawValue)\0").utf8)
            var expectedLenBE = UInt32(expectedPayload.count).bigEndian
            let expectedFrame = Data(bytes: &expectedLenBE, count: 4) + expectedPayload
            XCTAssertEqual(frame, expectedFrame, "wire frame must be u32be + <token>\\0probe-folder:\(folder.rawValue)\\0")
        }

        let (denied, _) = try runMockRoundTrip(folder: .desktop, reply: "folder denied\n")
        XCTAssertEqual(denied, .denied)

        let (badTok, _) = try runMockRoundTrip(folder: .documents, reply: "error bad token\n")
        XCTAssertEqual(badTok, .unavailable)

        let (unsupported, _) = try runMockRoundTrip(folder: .downloads, reply: "folder unsupported\n")
        XCTAssertEqual(unsupported, .unavailable)
    }
}
