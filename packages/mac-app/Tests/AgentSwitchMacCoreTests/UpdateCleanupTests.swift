import XCTest
@testable import AgentSwitchMacCore

/// After a new copy did not start: its service and helpers are stopped, the held terminals are not (review #4069).
final class UpdateCleanupTests: XCTestCase {
    private let app = "/Applications/AgentSwitch.app"

    func testTheHeldTerminalsAndWhatRunsUnderThemAreSpared() {
        let ps = """
          1     0 /sbin/launchd
        500     1 /Applications/AgentSwitch.app/Contents/MacOS/AgentSwitch
        501   500 /Applications/AgentSwitch.app/Contents/Resources/runtime/node/bin/node --no-warnings=ExperimentalWarning /Applications/AgentSwitch.app/Contents/Resources/runtime/daemon/dist/cli.js serve
        502   501 /Applications/AgentSwitch.app/Contents/Resources/runtime/python/bin/secret-gate model-proxy
        600     1 /Applications/AgentSwitch.app/Contents/Resources/runtime/daemon/native/build/pty-hold /Users/u/Library/Application Support/AgentSwitch/terminals/ab12cd34/hold.sock
        601   600 /Users/u/.local/bin/claude --settings /Users/u/Library/Application Support/AgentSwitch/terminals/ab12cd34/settings.json
        602   601 /Applications/AgentSwitch.app/Contents/Resources/runtime/node/bin/node /Applications/AgentSwitch.app/Contents/Resources/runtime/daemon/dist/terminals/hookClient.js
        700     1 /Applications/AgentSwitch Copy.app/Contents/MacOS/AgentSwitch
        800     1 /usr/bin/vim /Applications/AgentSwitch.app/notes.txt
        """
        let table = UpdateCleanup.parse(ps)
        XCTAssertEqual(table.count, 9)
        XCTAssertEqual(table[4].command.hasSuffix("ab12cd34/hold.sock"), true, "a command line with spaces stays whole")
        XCTAssertEqual(UpdateCleanup.victims(table, bundle: app, own: 999), [500, 501, 502],
                       "the failed copy, its service and gate; not the holder, its agent or the hook under it, another bundle, or a file named")
        XCTAssertEqual(UpdateCleanup.victims(table, bundle: app, own: 500), [501, 502], "never the app doing it")
    }

    func testWithoutHoldingItIsWhatItWas() {
        let table = UpdateCleanup.parse("""
        501 1 /Applications/AgentSwitch.app/Contents/Resources/runtime/node/bin/node cli.js serve
        601 501 /Applications/AgentSwitch.app/Contents/Resources/runtime/node/bin/node hookClient.js
        """)
        XCTAssertEqual(UpdateCleanup.victims(table, bundle: app, own: 1), [501, 601])
        XCTAssertTrue(UpdateCleanup.isHolder("/A.app/Contents/Resources/runtime/daemon/native/build/pty-hold /tmp/s"))
        XCTAssertFalse(UpdateCleanup.isHolder("/usr/bin/grep pty-hold"))
    }

    /// Real processes in a made-up bundle: a "service" run from its runtime, and a "holder" (a shell copied to
    /// native/build/pty-hold) with a program from the same runtime under it. Only the service is picked.
    func testOnThisMacsProcessTableOnlyTheServiceIsPicked() throws {
        let bundle = TestSupport.tempDir("cleanup").appendingPathComponent("AgentSwitch.app")
        let runtime = bundle.appendingPathComponent("Contents/Resources/runtime")
        let fm = FileManager.default
        let node = runtime.appendingPathComponent("node/bin/node"), holder = runtime.appendingPathComponent("daemon/native/build/pty-hold")
        // Scripts, not copied system programs (macOS may refuse to run those): their command lines name the same paths.
        for (script, to) in [("#!/bin/sh\nsleep \"$1\"\n", node), ("#!/bin/sh\n'\(node.path)' 31\n", holder)] {
            try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
            try script.write(to: to, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: to.path)
        }
        defer { try? fm.removeItem(at: bundle.deletingLastPathComponent()) }
        let service = try Foundation.Process.run(node, arguments: ["30"])
        let held = try Foundation.Process.run(holder, arguments: ["/tmp/hold.sock"])
        defer { for p in [service, held] where p.isRunning { kill(p.processIdentifier, SIGKILL) } }
        var picked: [Int32] = [], agent: UpdateCleanup.Process?
        for _ in 0..<50 {
            let table = UpdateCleanup.table()
            agent = table.first { $0.ppid == held.processIdentifier }
            picked = UpdateCleanup.victims(table, bundle: bundle.path, own: getpid())
            if agent != nil { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        XCTAssertNotNil(agent, "the holder's program is running")
        XCTAssertEqual(picked, [service.processIdentifier])
        if let agent { kill(agent.pid, SIGKILL) }
    }
}
