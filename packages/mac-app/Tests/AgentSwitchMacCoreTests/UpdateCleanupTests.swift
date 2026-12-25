import XCTest
@testable import AgentSwitchMacCore

/// After a new copy did not start: its service and helpers are stopped, the held terminals are not (review #4069), and
/// nothing is picked for an argument that names the bundle (review #4092).
final class UpdateCleanupTests: XCTestCase {
    private let app = "/Applications/AgentSwitch.app"

    func testTheProgramsPathDecidesAndTheHeldTerminalsAreSpared() {
        let rt = "/Applications/AgentSwitch.app/Contents/Resources/runtime"
        let table: [UpdateCleanup.Process] = [
            .init(pid: 1, ppid: 0, command: "/sbin/launchd", executable: "/sbin/launchd"),
            .init(pid: 500, ppid: 1, command: "\(app)/Contents/MacOS/AgentSwitch", executable: "\(app)/Contents/MacOS/AgentSwitch"),
            .init(pid: 501, ppid: 500, command: "\(rt)/node/bin/node \(rt)/daemon/dist/cli.js serve", executable: "\(rt)/node/bin/node"),
            .init(pid: 502, ppid: 501, command: "\(rt)/python/bin/python3 \(rt)/python/bin/secret-gate model-proxy", executable: "\(rt)/python/bin/python3"),
            .init(pid: 600, ppid: 1, command: "\(rt)/daemon/native/build/pty-hold /Users/u/Library/Application Support/AgentSwitch/terminals/ab12cd34/hold.sock",
                  executable: "\(rt)/daemon/native/build/pty-hold"),
            .init(pid: 601, ppid: 600, command: "/Users/u/.local/bin/claude", executable: "/Users/u/.local/share/claude/versions/2.1.0"),
            .init(pid: 602, ppid: 601, command: "\(rt)/node/bin/node \(rt)/daemon/dist/terminals/hookClient.js", executable: "\(rt)/node/bin/node"),
            // #5496: AgentSwitch Keeper.app holder (with spaces in both Application Support and Keeper bundle name)
            // and a descendant hook running node from the app bundle must both be spared.
            .init(pid: 610, ppid: 1, command: "/Users/u/Library/Application Support/AgentSwitch/bin/AgentSwitch Keeper.app/Contents/MacOS/pty-hold /Users/u/Library/Application Support/AgentSwitch/terminals/ef56/hold.sock",
                  executable: "/Users/u/Library/Application Support/AgentSwitch/bin/AgentSwitch Keeper.app/Contents/MacOS/pty-hold"),
            .init(pid: 611, ppid: 610, command: "/Users/u/.local/bin/claude", executable: "/Users/u/.local/bin/claude"),
            .init(pid: 612, ppid: 611, command: "\(rt)/node/bin/node \(rt)/daemon/dist/terminals/hookClient.js", executable: "\(rt)/node/bin/node"),
            .init(pid: 700, ppid: 1, command: "/Applications/AgentSwitch Copy.app/Contents/MacOS/AgentSwitch", executable: "/Applications/AgentSwitch Copy.app/Contents/MacOS/AgentSwitch"),
            // Review #4092: another program given a file in the bundle.
            .init(pid: 800, ppid: 1, command: "/bin/sh -c read a sh \(app)/Contents/Info.plist", executable: "/bin/sh"),
            .init(pid: 801, ppid: 1, command: "/usr/bin/vim \(app)/Contents/Resources/runtime/node/bin/node", executable: "/usr/bin/vim"),
            // Its program not read: left alone.
            .init(pid: 900, ppid: 1, command: "\(rt)/node/bin/node x", executable: nil),
        ]
        XCTAssertEqual(UpdateCleanup.victims(table, bundle: app, own: 999), [500, 501, 502],
                       "the failed copy, its service and gate; not the holder or what runs under it, another bundle, or a program only naming the bundle")
        XCTAssertEqual(UpdateCleanup.victims(table, bundle: app, own: 500), [501, 502], "never the app doing it")
    }

    func testPsLinesAreReadWhole() {
        let table = UpdateCleanup.parse("""
          600     1 /A.app/Contents/Resources/runtime/daemon/native/build/pty-hold /Users/u/Library/Application Support/x/hold.sock
        bad line
        """)
        XCTAssertEqual(table.count, 1)
        XCTAssertTrue(table[0].command.hasSuffix("Application Support/x/hold.sock"))
        XCTAssertTrue(UpdateCleanup.isHolder(table[0].command))
        XCTAssertTrue(UpdateCleanup.isHolder("/Users/u/Library/Application Support/AgentSwitch/bin/pty-hold /tmp/hold.sock"))
        XCTAssertTrue(UpdateCleanup.isHolder("/Users/u/Library/Application Support/AgentSwitch/bin/pty-hold --spawner /tmp/s.sock /tmp/tok"))
        XCTAssertTrue(UpdateCleanup.isHolder("/Users/u/bin/pty-hold"))
        XCTAssertTrue(UpdateCleanup.isHolder("/Users/u/Library/Application Support/AgentSwitch/bin/AgentSwitch Keeper.app/Contents/MacOS/pty-hold"))
        XCTAssertTrue(UpdateCleanup.isHolder("/Users/u/Library/Application Support/AgentSwitch/bin/AgentSwitch Keeper.app/Contents/MacOS/pty-hold /Users/u/Library/Application Support/x/hold.sock"))
        XCTAssertTrue(UpdateCleanup.isHolder("/Users/u/Library/Application Support/AgentSwitch/bin/AgentSwitch Keeper.app/Contents/MacOS/pty-hold --spawner /tmp/s.sock /tmp/tok"))
        XCTAssertFalse(UpdateCleanup.isHolder("/usr/bin/grep pty-hold"))
        XCTAssertFalse(UpdateCleanup.isHolder("/usr/bin/vim /Users/u/Library/Application Support/AgentSwitch/bin/AgentSwitch Keeper.app/Contents/MacOS/pty-hold"))
        XCTAssertFalse(UpdateCleanup.isHolder("/bin/sh -c cat /Users/u/Library/Application Support/AgentSwitch/bin/AgentSwitch Keeper.app/Contents/MacOS/pty-hold"))
        XCTAssertFalse(UpdateCleanup.isHolder("/usr/bin/grep /bin/pty-hold"))
    }

    /// Real processes in a made-up bundle with a space in its name (review #4092's case): a "service" compiled into its
    /// runtime, a "holder" (a script at native/build/pty-hold) with that program under it, and a shell outside given a
    /// file in the bundle. Only the service is picked.
    func testOnThisMacsProcessTableOnlyTheServiceIsPicked() throws {
        let root = TestSupport.tempDir("cleanup")
        defer { try? FileManager.default.removeItem(at: root) }
        let bundle = root.appendingPathComponent("Demo With Spaces.app")
        let runtime = bundle.appendingPathComponent("Contents/Resources/runtime")
        let fm = FileManager.default
        let node = runtime.appendingPathComponent("node/bin/node"), holder = runtime.appendingPathComponent("daemon/native/build/pty-hold")
        for dir in [node, holder] { try fm.createDirectory(at: dir.deletingLastPathComponent(), withIntermediateDirectories: true) }
        let cc = Foundation.Process()
        cc.executableURL = URL(fileURLWithPath: "/usr/bin/cc")
        cc.arguments = ["-x", "c", "-", "-o", node.path]
        let src = Pipe()
        cc.standardInput = src
        try cc.run()
        try src.fileHandleForWriting.write(contentsOf: Data("#include <unistd.h>\nint main(void){sleep(20);return 0;}\n".utf8))
        try src.fileHandleForWriting.close()
        cc.waitUntilExit()
        try XCTSkipIf(cc.terminationStatus != 0, "no C compiler")
        try "#!/bin/sh\n\"\(node.path)\" child\n".write(to: holder, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: holder.path)
        try Data().write(to: bundle.appendingPathComponent("Contents/Info.plist"))

        let service = try Foundation.Process.run(node, arguments: ["serve"])
        let held = try Foundation.Process.run(holder, arguments: ["/tmp/hold.sock"])
        let other = try Foundation.Process.run(URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "sleep 20", "sh", bundle.appendingPathComponent("Contents/Info.plist").path])
        var agent: Int32?
        defer {
            for pid in [service.processIdentifier, held.processIdentifier, other.processIdentifier] + (agent.map { [$0] } ?? []) { kill(pid, SIGKILL) }
        }
        let ours: Set<Int32> = [service.processIdentifier, held.processIdentifier, other.processIdentifier]
        var picked: [Int32] = []
        for _ in 0..<50 {
            let table = UpdateCleanup.table()
            agent = table.first { $0.ppid == held.processIdentifier }?.pid
            // Only this test's processes: whatever else this Mac runs is not looked at.
            let mine = table.filter { ours.contains($0.pid) || $0.pid == agent || $0.pid == 1 }
            picked = UpdateCleanup.victims(mine, bundle: bundle.path, own: getpid())
            if agent != nil { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        XCTAssertNotNil(agent, "the holder's program is running")
        XCTAssertEqual(picked, [service.processIdentifier], "the service only: not the held program, not the shell given a file in the bundle")
    }
}
