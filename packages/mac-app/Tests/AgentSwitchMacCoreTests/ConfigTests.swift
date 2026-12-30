import Darwin
import XCTest
@testable import AgentSwitchMacCore

final class PathsTests: XCTestCase {
    private let home = URL(fileURLWithPath: "/Users/someone")

    func testDefaultsFollowTheContract() {
        let p = AppPaths.resolve(environment: [:], userHome: home, bundleResources: URL(fileURLWithPath: "/Applications/AgentSwitch.app/Contents/Resources"))
        XCTAssertEqual(p.agentswitchHome.path, "/Users/someone/Library/Application Support/AgentSwitch")
        XCTAssertEqual(p.gateHome.path, "/Users/someone/.secret-gate")
        XCTAssertEqual(p.logsDir.path, "/Users/someone/Library/Logs/AgentSwitch")
        XCTAssertEqual(p.daemonLog.lastPathComponent, "daemon.log")
        XCTAssertEqual(p.runtime.node.path, "/Applications/AgentSwitch.app/Contents/Resources/runtime/node/bin/node")
        XCTAssertEqual(p.runtime.daemonCLI.path, "/Applications/AgentSwitch.app/Contents/Resources/runtime/daemon/dist/cli.js")
        XCTAssertEqual(p.runtime.secretGate.path, "/Applications/AgentSwitch.app/Contents/Resources/runtime/python/bin/secret-gate")
    }

    func testEnvironmentOverridesWin() {
        let env = ["AGENTSWITCH_HOME": "/tmp/as", "SECRET_GATE_HOME": "/tmp/sg", "AGENTSWITCH_APP_LOGS": "/tmp/logs",
                   "AGENTSWITCH_APP_RUNTIME": "/tmp/rt"]
        let p = AppPaths.resolve(environment: env, userHome: home, bundleResources: nil, runtimeRoot: "/ignored", allowRuntimeOverride: true)
        XCTAssertEqual(p.agentswitchHome.path, "/tmp/as")
        XCTAssertEqual(p.gateHome.path, "/tmp/sg")
        XCTAssertEqual(p.logsDir.path, "/tmp/logs")
        XCTAssertEqual(p.runtime.root.path, "/tmp/rt")
        XCTAssertEqual(p.appLockFile.path, "/tmp/as/run/app.lock")
        let q = AppPaths.resolve(environment: [:], userHome: home, bundleResources: nil, runtimeRoot: "/opt/rt", allowRuntimeOverride: true)
        XCTAssertEqual(q.runtime.root.path, "/opt/rt")
    }

    func testReleaseRunsOnlyTheBundledRuntime() {
        let bundle = URL(fileURLWithPath: "/Applications/AgentSwitch.app/Contents/Resources")
        let env = ["AGENTSWITCH_HOME": "/tmp/as", "AGENTSWITCH_APP_RUNTIME": "/tmp/evil"]
        let p = AppPaths.resolve(environment: env, userHome: home, bundleResources: bundle, runtimeRoot: "/tmp/evil2")
        XCTAssertEqual(p.runtime.root.path, "/Applications/AgentSwitch.app/Contents/Resources/runtime")
        XCTAssertEqual(p.agentswitchHome.path, "/tmp/as", "the smoke-test home override stays")
        let explicit = AppPaths.resolve(environment: env, userHome: home, bundleResources: bundle, runtimeRoot: "/tmp/evil2",
                                        allowRuntimeOverride: false)
        XCTAssertEqual(explicit.runtime.root, p.runtime.root)
    }

    func testRuntimeMissingAndVersions() throws {
        let root = TestSupport.tempDir("rt")
        let layout = RuntimeLayout(root: root)
        XCTAssertEqual(layout.missing().count, 3)
        try "node=24.21.0\npython = 3.12.14\n\nbad line\n".write(to: layout.versionsFile, atomically: true, encoding: .utf8)
        XCTAssertEqual(layout.versions(), ["node": "24.21.0", "python": "3.12.14"])
    }
}

final class SettingsTests: XCTestCase {
    func testDefaultsAndProblems() {
        XCTAssertEqual(PortSettings.defaults, PortSettings(local: 4711, remote: 4713, opencode: 4712))
        XCTAssertEqual(PortSettings.defaults.problems(), [])
        XCTAssertEqual(PortSettings.defaults.with(remote: 4711).problems(), ["三个端口必须互不相同"])
        XCTAssertEqual(PortSettings.defaults.with(opencode: 80).problems().count, 1)
    }

    func testLoadFallsBackKeyByKey() {
        // A gate port kept from before the gate's own process went is not read.
        let stored: [String: Int] = ["localPort": 4811, "gatePort": 8180]
        let s = PortSettings.load { stored[$0] }
        XCTAssertEqual(s, PortSettings(local: 4811, remote: 4713, opencode: 4712))
        XCTAssertNil(s.keyed["gatePort"])
        XCTAssertEqual(PortSettings.load { s.keyed[$0] }, s)
    }

    func testDaemonOptions() {
        XCTAssertEqual(DaemonOptions.load { _ in nil }, .standard)
        let echo = DaemonOptions.load { ["executors": "echo", "router": "echo"][$0] }
        XCTAssertEqual(echo, DaemonOptions(executors: "echo", router: "echo"))
        XCTAssertEqual(DaemonOptions.load { ["executors": "bogus", "router": "x"][$0] }, .standard)
    }

    func testRemoteAccessDefaultsOn() {
        XCTAssertTrue(RemoteAccess.load { _ in nil })
        XCTAssertFalse(RemoteAccess.load { ["remoteAccess": false][$0] })
        XCTAssertTrue(RemoteAccess.load { ["remoteAccess": true][$0] })
    }
}

final class ChildEnvironmentTests: XCTestCase {
    private let paths = AppPaths.resolve(environment: [:], userHome: URL(fileURLWithPath: "/Users/u"),
                                         bundleResources: URL(fileURLWithPath: "/A.app/Contents/Resources"))

    func testBaseKeepsOnlyTheAllowList() {
        let base = ChildEnvironment.base(from: ["HOME": "/Users/u", "USER": "u", "HTTPS_PROXY": "http://x", "http_proxy": "http://x",
                                                "ANTHROPIC_API_KEY": "sk", "SSH_AUTH_SOCK": "/tmp/s"], userHome: paths.userHome)
        XCTAssertEqual(base["USER"], "u")
        XCTAssertEqual(base["SSH_AUTH_SOCK"], "/tmp/s")
        XCTAssertEqual(base["LANG"], ChildEnvironment.fallbackLang)
        XCTAssertNil(base["HTTPS_PROXY"])
        XCTAssertNil(base["http_proxy"])
        XCTAssertNil(base["ANTHROPIC_API_KEY"])
    }

    func testDaemonEnvironment() {
        let env = ChildEnvironment.daemon(base: ["HOME": "/Users/u"], paths: paths, ports: .defaults.with(local: 4811),
                                          options: .standard, path: "/opt/homebrew/bin:/usr/bin")
        XCTAssertEqual(env["AGENTSWITCH_HOME"], "/Users/u/Library/Application Support/AgentSwitch")
        XCTAssertEqual(env["AGENTSWITCH_PORT"], "4811")
        XCTAssertEqual(env["AGENTSWITCH_REMOTE"], "1")
        XCTAssertEqual(env["AGENTSWITCH_REMOTE_PORT"], "4713")
        XCTAssertEqual(env["AGENTSWITCH_OPENCODE_PORT"], "4712")
        XCTAssertEqual(env["AGENTSWITCH_EXECUTORS"], "real")
        XCTAssertNil(env["AGENTSWITCH_ROUTER"])
        XCTAssertEqual(env["SECRET_GATE_HOME"], "/Users/u/.secret-gate")
        XCTAssertEqual(env["SECRET_GATE_BIN"], "/A.app/Contents/Resources/runtime/python/bin/secret-gate")
        XCTAssertNil(env["SECRET_GATE_PROXY"], "the old credential proxy is not run")
        XCTAssertNil(env["SECRET_GATE_PUBLIC"])
        XCTAssertEqual(env["PATH"], "/opt/homebrew/bin:/usr/bin")
        XCTAssertNil(env["NODE_OPTIONS"], "never leaks into executor shells")
        XCTAssertEqual(env["TAILSCALE_BE_CLI"], "1")
        XCTAssertNil(env["AGENTSWITCH_REMOTE_NAME"])
        let named = ChildEnvironment.daemon(base: [:], paths: paths, ports: .defaults, options: .standard, path: "",
                                            remoteName: "小明的 Mac", opencodeBinary: "/Users/u/.opencode/bin/opencode",
                                            claudeBinary: "/Users/u/.local/bin/claude")
        XCTAssertEqual(named["AGENTSWITCH_REMOTE_NAME"], "小明的 Mac")
        XCTAssertEqual(named["CLAUDE_BIN"], "/Users/u/.local/bin/claude")
        XCTAssertNil(env["CLAUDE_BIN"], "unset: the daemon falls back to the SDK's bundled CLI")
        XCTAssertEqual(named["OPENCODE_BIN"], "/Users/u/.opencode/bin/opencode")
        let echo = ChildEnvironment.daemon(base: [:], paths: paths, ports: .defaults, options: DaemonOptions(executors: "echo", router: "echo"), path: "")
        XCTAssertEqual(echo["AGENTSWITCH_EXECUTORS"], "echo")
        XCTAssertEqual(echo["AGENTSWITCH_ROUTER"], "echo")
    }

    func testRemoteOffStartsTheDaemonWithoutItsRemoteListener() {
        let env = ChildEnvironment.daemon(base: [:], paths: paths, ports: .defaults, options: .standard, path: "",
                                          remote: false, remoteName: "小明的 Mac")
        XCTAssertEqual(env["AGENTSWITCH_REMOTE"], "0")
        XCTAssertNil(env["AGENTSWITCH_REMOTE_PORT"])
        XCTAssertNil(env["AGENTSWITCH_REMOTE_NAME"])
        XCTAssertEqual(env["AGENTSWITCH_PORT"], "4711")
        let off = RuntimeConfig(paths: paths, ports: .defaults, options: .standard, path: "/usr/bin", baseEnvironment: [:], remoteEnabled: false)
        XCTAssertEqual(RuntimePlan.daemonSpec(off).environment["AGENTSWITCH_REMOTE"], "0")
        XCTAssertEqual(RuntimePlan.daemonPorts(off).map(\.port), [4711], "a busy remote port does not matter while remote is off")
        let on = RuntimeConfig(paths: paths, ports: .defaults, options: .standard, path: "/usr/bin", baseEnvironment: [:])
        XCTAssertEqual(RuntimePlan.daemonPorts(on).map(\.port), [4711, 4713])
    }

    /// Keep Terminals Running (docs/terminal-v0.md §10): off by default, the daemon then not told to hold; on, it is.
    func testKeepTerminalsRunningStartsTheDaemonHoldingItsTerminals() {
        XCTAssertFalse(HoldTerminals.load { _ in nil })
        XCTAssertTrue(HoldTerminals.load { ["holdTerminals": true][$0] })
        let off = RuntimeConfig(paths: paths, ports: .defaults, options: .standard, path: "/usr/bin", baseEnvironment: [:])
        XCTAssertNil(RuntimePlan.daemonSpec(off).environment["AGENTSWITCH_HOLD_TERMINALS"])
        let on = RuntimeConfig(paths: paths, ports: .defaults, options: .standard, path: "/usr/bin", baseEnvironment: [:], holdTerminals: true)
        XCTAssertEqual(RuntimePlan.daemonSpec(on).environment["AGENTSWITCH_HOLD_TERMINALS"], "1")
        XCTAssertNotEqual(on, off, "a change is a new config, applied at the next start")
        // Turned off while the service holds: its terminals are ended before it stops; nothing else asks for that.
        XCTAssertTrue(HoldTerminals.endsHeldAtStop(applied: true, chosen: false))
        XCTAssertFalse(HoldTerminals.endsHeldAtStop(applied: true, chosen: true))
        XCTAssertFalse(HoldTerminals.endsHeldAtStop(applied: false, chosen: false))
        XCTAssertFalse(HoldTerminals.endsHeldAtStop(applied: false, chosen: true))
        XCTAssertNil(HoldTerminals.pendingNote(applied: true, chosen: true, running: true))
        XCTAssertNil(HoldTerminals.pendingNote(applied: false, chosen: true, running: false), "nothing runs: it applies at the start")
        XCTAssertNotNil(HoldTerminals.pendingNote(applied: false, chosen: true, running: true))
        XCTAssertNotNil(HoldTerminals.pendingNote(applied: true, chosen: false, running: true))
        XCTAssertFalse(HoldTerminals.quitText(holding: true).contains("。"))
        // Settings in English, as the rest of them (user #4061).
        for text in [HoldTerminals.pendingNote(applied: false, chosen: true, running: true)!,
                     HoldTerminals.pendingNote(applied: true, chosen: false, running: true)!] {
            XCTAssertTrue(text.unicodeScalars.allSatisfy(\.isASCII), text)
        }
        XCTAssertTrue(HoldTerminals.quitText(holding: true).contains("接回"))
        XCTAssertTrue(HoldTerminals.quitText(holding: false).contains("终端和任务将中断"))
        XCTAssertFalse(HoldTerminals.summaryNote.hasSuffix("."))
        XCTAssertFalse(HoldTerminals.summaryNote.contains("。"))
        XCTAssertFalse(HoldTerminals.backgroundServiceNote.hasSuffix("."))
        XCTAssertFalse(HoldTerminals.backgroundServiceNote.contains("。"))
        XCTAssertFalse(HoldTerminals.backgroundServiceNote.contains("Full Disk Access"))
        XCTAssertFalse(HoldTerminals.deniedFoldersNote.hasSuffix("."))
        XCTAssertFalse(HoldTerminals.deniedFoldersNote.contains("。"))
        XCTAssertTrue(HoldTerminals.deniedFoldersNote.contains("AgentSwitch Keeper"))
        XCTAssertEqual(paths.runtime.keeperApp?.path, "/A.app/Contents/Helpers/AgentSwitch Keeper.app")
        XCTAssertEqual(paths.stableKeeperApp.path, "/Users/u/Library/Application Support/AgentSwitch/bin/AgentSwitch Keeper.app")
        XCTAssertEqual(paths.stableKeeperExecutable.path, "/Users/u/Library/Application Support/AgentSwitch/bin/AgentSwitch Keeper.app/Contents/MacOS/pty-hold")
    }

    /// `#5471`: `AGENTSWITCH_PTY_SPAWNER` and `AGENTSWITCH_PTY_SPAWNER_TOKEN_FILE` are passed only when `holdTerminals` is on.
    func testDaemonEnvironmentPassesPtySpawnerOnlyWhenHoldTerminalsIsOn() {
        let ep = PtySpawnerEndpoint(socket: "/tmp/as-spawner-501-deadbeef/s.sock", tokenFile: "/Users/u/run/pty-spawner.token")
        let offWithEp = ChildEnvironment.daemon(base: [:], paths: paths, ports: .defaults, options: .standard, path: "",
                                                holdTerminals: false, ptySpawner: ep)
        XCTAssertNil(offWithEp[HoldTerminals.environmentKey])
        XCTAssertNil(offWithEp[PtySpawnerService.socketEnvironmentKey])
        XCTAssertNil(offWithEp[PtySpawnerService.tokenFileEnvironmentKey])

        let onWithoutEp = ChildEnvironment.daemon(base: [:], paths: paths, ports: .defaults, options: .standard, path: "",
                                                  holdTerminals: true, ptySpawner: nil)
        XCTAssertEqual(onWithoutEp[HoldTerminals.environmentKey], "1")
        XCTAssertNil(onWithoutEp[PtySpawnerService.socketEnvironmentKey])
        XCTAssertNil(onWithoutEp[PtySpawnerService.tokenFileEnvironmentKey])

        let onWithEp = RuntimeConfig(paths: paths, ports: .defaults, options: .standard, path: "/usr/bin", baseEnvironment: [:],
                                     holdTerminals: true, ptySpawner: ep)
        let specEnv = RuntimePlan.daemonSpec(onWithEp).environment
        XCTAssertEqual(specEnv[HoldTerminals.environmentKey], "1")
        XCTAssertEqual(specEnv[PtySpawnerService.socketEnvironmentKey], ep.socket)
        XCTAssertEqual(specEnv[PtySpawnerService.tokenFileEnvironmentKey], ep.tokenFile)
    }

    /// Lead #4089: a new Local port with terminals held asks first; the same port, or nothing held, does not.
    func testANewLocalPortWithTerminalsHeldAsksFirst() {
        let now = PortSettings.defaults, moved = PortSettings.defaults.with(local: 4811)
        XCTAssertTrue(HoldTerminals.portChangeAsks(applied: true, running: 2, from: now, to: moved))
        XCTAssertTrue(HoldTerminals.portChangeAsks(applied: true, running: nil, from: now, to: moved), "the service not asked: asked anyway")
        XCTAssertFalse(HoldTerminals.portChangeAsks(applied: true, running: 0, from: now, to: moved), "nothing running")
        XCTAssertFalse(HoldTerminals.portChangeAsks(applied: false, running: 2, from: now, to: moved), "not holding: they end with the restart as always")
        XCTAssertFalse(HoldTerminals.portChangeAsks(applied: true, running: 2, from: now, to: now))
        let remoteOnly = now.with(remote: 4813)
        XCTAssertFalse(HoldTerminals.portChangeAsks(applied: true, running: 2, from: now, to: remoteOnly), "only the Local port is what they call")
        let text = HoldTerminals.portAlertText(running: 2, from: 4711, to: 4811)
        XCTAssertTrue(text.contains("2 terminals") && text.contains("4711") && text.contains("4811"), text)
        XCTAssertTrue(HoldTerminals.portAlertText(running: 1, from: 4711, to: 4811).hasPrefix("The terminal kept running is"))
        for t in [text, HoldTerminals.portAlertTitle, HoldTerminals.portAlertEnd, HoldTerminals.portAlertText(running: nil, from: 1, to: 2)] {
            XCTAssertTrue(t.unicodeScalars.allSatisfy(\.isASCII), t)
        }
    }

    func testDaemonPreflightSkipsTheRemotePortWhenRemoteIsOff() async throws {
        let root = TestSupport.tempDir("preflight")
        let runtime = root.appendingPathComponent("runtime")
        for file in ["node/bin/node", "daemon/dist/cli.js"] {
            let url = runtime.appendingPathComponent(file)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: url)
        }
        let paths = AppPaths(userHome: root, agentswitchHome: root.appendingPathComponent("home"), gateHome: root.appendingPathComponent("sg"),
                             logsDir: root.appendingPathComponent("logs"), runtime: RuntimeLayout(root: runtime))
        let busy = CannedServer(response: "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
        defer { busy.stop() }
        let ports = PortSettings(local: TestSupport.freePort(), remote: busy.port, opencode: TestSupport.freePort())
        let on = RuntimeConfig(paths: paths, ports: ports, options: .standard, path: "/usr/bin", baseEnvironment: [:])
        guard case .fail(let why) = await RuntimePreflight.daemon(on, vaultKey: {
            XCTFail("A failed preflight must not read the vault key")
            return nil
        }) else { return XCTFail("remote port is busy") }
        XCTAssertTrue(why.contains("远程接口 \(busy.port)"), why)
        let off = RuntimeConfig(paths: paths, ports: ports, options: .standard, path: "/usr/bin", baseEnvironment: [:], remoteEnabled: false)
        let fixture = String(repeating: "a", count: 64)
        guard case .launch(let spec) = await RuntimePreflight.daemon(off, vaultKey: { fixture }) else {
            return XCTFail("remote off ignores the remote port")
        }
        XCTAssertEqual(spec.environment["AGENTSWITCH_REMOTE"], "0")
        XCTAssertEqual(spec.stdinLine, fixture)
        XCTAssertEqual(spec.environment["AGENTSWITCH_VAULT_STDIN"], "1")
        XCTAssertFalse(spec.environment.values.contains { $0.contains(fixture) })
        XCTAssertFalse(spec.arguments.contains { $0.contains(fixture) })
        guard case .launch(let next) = await RuntimePreflight.daemon(off) else { return XCTFail("second launch") }
        XCTAssertNil(next.stdinLine)
        XCTAssertNil(next.environment["AGENTSWITCH_VAULT_STDIN"])
    }

    func testLaunchSpec() {
        let config = RuntimeConfig(paths: paths, ports: .defaults, options: .standard, path: "/usr/bin", baseEnvironment: ["HOME": "/Users/u"])
        let daemon = RuntimePlan.daemonSpec(config)
        XCTAssertNil(daemon.stdinLine)
        XCTAssertNil(daemon.environment["AGENTSWITCH_VAULT_STDIN"])
        XCTAssertEqual(daemon.executable, paths.runtime.node)
        XCTAssertEqual(daemon.arguments, ["--no-warnings=ExperimentalWarning", paths.runtime.daemonCLI.path, "serve"])
        XCTAssertEqual(daemon.stopSignal, SIGINT)
        XCTAssertEqual(daemon.environment["AGENTSWITCH_REMOTE"], "1")
        XCTAssertEqual(daemon.pidFile, paths.daemonPidFile)
    }

    func testPortProblemMessage() {
        XCTAssertNil(RuntimePlan.daemonPortProblem(busy: []))
        let msg = RuntimePlan.daemonPortProblem(busy: [(label: "本地接口", port: 4711)])
        XCTAssertTrue(msg?.contains("本地接口 4711") ?? false)
    }
}

final class LoginShellPathTests: XCTestCase {
    func testExtractIgnoresNoise() {
        let out = "Last login: today\nwelcome\n__AGENTSWITCH_PATH_BEGIN__/opt/homebrew/bin:/usr/bin__AGENTSWITCH_PATH_END__%"
        XCTAssertEqual(LoginShellPath.extract(from: out), "/opt/homebrew/bin:/usr/bin")
        XCTAssertNil(LoginShellPath.extract(from: "no markers"))
        XCTAssertNil(LoginShellPath.extract(from: "__AGENTSWITCH_PATH_BEGIN____AGENTSWITCH_PATH_END__"))
    }

    func testMergeKeepsShellOrderAndAddsFallbacks() {
        let merged = LoginShellPath.merge(shellPath: "/Users/u/.local/bin:/usr/bin:/custom::/usr/bin", home: "/Users/u")
        XCTAssertEqual(merged.split(separator: ":").map(String.init), [
            "/Users/u/.local/bin", "/usr/bin", "/custom", "/opt/homebrew/bin", "/usr/local/bin", "/Users/u/.opencode/bin",
            "/bin", "/usr/sbin", "/sbin",
        ])
        XCTAssertTrue(LoginShellPath.merge(shellPath: nil, home: "/h").hasPrefix("/opt/homebrew/bin:/usr/local/bin:/h/.local/bin:/h/.opencode/bin"))
    }

    func testResolvesThroughARealShell() async throws {
        let dir = TestSupport.tempDir("shell")
        let shell = dir.appendingPathComponent("fakeshell")
        // A "login shell" whose profile sets PATH, then runs the command it is given.
        try "#!/bin/sh\nPATH=/from/profile:/usr/bin:/bin\nexport PATH\necho banner\nshift\nexec /bin/sh -c \"$1\"\n".write(to: shell, atomically: true, encoding: .utf8)
        chmod(shell.path, 0o755)
        let r = await LoginShellPath.resolve(shell: shell.path, home: "/Users/u", base: [:])
        XCTAssertEqual(r.source, .loginShell)
        XCTAssertTrue(r.path.hasPrefix("/from/profile:/usr/bin:/bin:"), r.path)
    }

    func testHangingShellFallsBack() async throws {
        let dir = TestSupport.tempDir("hang")
        let shell = dir.appendingPathComponent("hangshell")
        try "#!/bin/sh\nsleep 30\n".write(to: shell, atomically: true, encoding: .utf8)
        chmod(shell.path, 0o755)
        let started = Date()
        let r = await LoginShellPath.resolve(shell: shell.path, home: "/Users/u", timeout: 0.5)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        XCTAssertEqual(r.source, .fallback)
        XCTAssertNotNil(r.note)
        XCTAssertTrue(r.path.contains("/opt/homebrew/bin"))
    }
}

final class LogFilesTests: XCTestCase {
    func testAppendRotateAndTail() throws {
        let dir = TestSupport.tempDir("logs")
        let url = dir.appendingPathComponent("sub/daemon.log")
        let h = try LogFiles.open(url, header: "first")
        try h.write(contentsOf: Data("line a\nline b\n".utf8))
        try h.close()
        LogFiles.appendLine(url, "exited")
        let tail = LogFiles.tail(url, maxLines: 3)
        XCTAssertTrue(tail.contains("line b"))
        XCTAssertTrue(tail.contains("exited"))
        let mode = (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int) ?? 0
        XCTAssertEqual(mode & 0o077, 0)
        XCTAssertTrue(LogFiles.shouldRotate(size: LogFiles.rotateBytes))
        XCTAssertFalse(LogFiles.shouldRotate(size: 10))
    }
}
