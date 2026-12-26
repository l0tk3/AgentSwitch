import XCTest
@testable import AgentSwitchMacCore

/// Unit tests for `#5816` (streaming CLI progress parsing, `ProcessRunner` live chunks, `AgentNative`/`AgentExtras`
/// streaming, and throttling) & `#5817` (`checkedAt` persistence and `AgentsBoard` backwards compatibility).
final class AgentUpdateProgressTests: XCTestCase {
    private var root: URL!
    private var bin: URL!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("agentswitch-progress-\(UUID().uuidString)")
        bin = root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - 1. Streaming Parser (`agy` 7 stages, `opencode` curl %, `claude`/`codex`/`grok`/`pi`, ANSI & \r)

    func testParsesAgySevenStagesAndUpToDate() {
        var parser = AgentUpdateProgress()
        let stream = """
        \u{1B}[36mChecking for updates...\u{1B}[0m
        Found new version 1.7.0
        Downloading update...
        Extracting files...
        Verification successful
        Installing update...
        """
        let updates = parser.feed(Data(stream.utf8)) + parser.finish()
        XCTAssertEqual(updates, [
            AgentUpdateSnapshot(detail: "Checking for updates…", fraction: nil),
            AgentUpdateSnapshot(detail: "Found 1.7.0…", fraction: nil),
            AgentUpdateSnapshot(detail: "Downloading 1.7.0…", fraction: nil),
            AgentUpdateSnapshot(detail: "Extracting…", fraction: 0.85),
            AgentUpdateSnapshot(detail: "Verifying…", fraction: 0.92),
            AgentUpdateSnapshot(detail: "Installing…", fraction: 0.96),
        ])
        XCTAssertEqual(parser.targetVersion, "1.7.0")

        var upToDateParser = AgentUpdateProgress()
        let noop = upToDateParser.feed(Data("Checking for updates...\nAlready up to date (1.6.4)\n".utf8))
        XCTAssertEqual(noop, [
            AgentUpdateSnapshot(detail: "Checking for updates…", fraction: nil),
            AgentUpdateSnapshot(detail: "Up to Date", fraction: nil),
        ])
    }

    func testParsesCurlCarriageReturnPercentagesAndChunkBoundaries() {
        var parser = AgentUpdateProgress()
        // Split right in the middle of a percentage and across \r boundaries.
        let part1 = Data("Downloading opencode\r### 12.".utf8)
        let part2 = Data("5%\r######### 45.2%\r".utf8)
        let part3 = Data("#################### 100.0%".utf8)

        let u1 = parser.feed(part1)
        let u2 = parser.feed(part2)
        let u3 = parser.feed(part3) + parser.finish()

        XCTAssertEqual(u1, [AgentUpdateSnapshot(detail: "Downloading…", fraction: nil)])
        XCTAssertEqual(u2, [
            AgentUpdateSnapshot(detail: "Downloading 13%", fraction: 0.125),
            AgentUpdateSnapshot(detail: "Downloading 45%", fraction: 0.452),
        ])
        XCTAssertEqual(u3, [AgentUpdateSnapshot(detail: "Downloading 100%", fraction: 1.0)])
    }

    func testParsesClaudeCodexGrokPiStagesAndStripsANSI() {
        var parser = AgentUpdateProgress()
        let raw = "\u{1B}[?25l⠋ Checking for updates\u{1B}[999D\u{1B}[J⠙ Updating to 2.2.0\n⠹ Downloading 60%\n⠸ Extracting archive\n⠼ Installing binary\u{1B}[?25h\n"
        let updates = parser.feed(Data(raw.utf8)) + parser.finish()
        XCTAssertEqual(updates, [
            AgentUpdateSnapshot(detail: "Checking for updates…", fraction: nil),
            AgentUpdateSnapshot(detail: "Updating to 2.2.0…", fraction: nil),
            AgentUpdateSnapshot(detail: "Downloading 60%", fraction: 0.6),
            AgentUpdateSnapshot(detail: "Extracting…", fraction: 0.85),
            AgentUpdateSnapshot(detail: "Installing…", fraction: 0.96),
        ])
    }

    func testGateThrottlesPercentSpamButPassesStageChangesAndCompletionImmediately() {
        let gate = AgentUpdateGate(interval: 0.15)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        XCTAssertTrue(gate.pass(AgentUpdateSnapshot(detail: "Checking for updates…", fraction: nil), now: t0))
        // Duplicate dropped.
        XCTAssertFalse(gate.pass(AgentUpdateSnapshot(detail: "Checking for updates…", fraction: nil), now: t0.addingTimeInterval(0.01)))
        // Stage transition passes immediately (< 0.15s).
        XCTAssertTrue(gate.pass(AgentUpdateSnapshot(detail: "Downloading 10%", fraction: 0.10), now: t0.addingTimeInterval(0.02)))
        // Rapid curl percentage within 0.15s throttled.
        XCTAssertFalse(gate.pass(AgentUpdateSnapshot(detail: "Downloading 11%", fraction: 0.11), now: t0.addingTimeInterval(0.05)))
        // After 0.15s passes.
        XCTAssertTrue(gate.pass(AgentUpdateSnapshot(detail: "Downloading 25%", fraction: 0.25), now: t0.addingTimeInterval(0.20)))
        // 100% completion always passes immediately.
        XCTAssertTrue(gate.pass(AgentUpdateSnapshot(detail: "Downloading 100%", fraction: 1.0), now: t0.addingTimeInterval(0.22)))
        // Stage switch to Extracting passes immediately.
        XCTAssertTrue(gate.pass(AgentUpdateSnapshot(detail: "Extracting…", fraction: 0.85), now: t0.addingTimeInterval(0.23)))
    }

    // MARK: - 2. Real ProcessRunner Streaming & AgentExtras/AgentNative Integration

    func testProcessRunnerStreamsChunksBeforeProcessExits() async throws {
        let script = bin.appendingPathComponent("stream.sh")
        try """
        #!/bin/sh
        echo "Checking for updates..."
        sleep 0.15
        echo "Downloading update..."
        sleep 0.15
        echo "Installing update..."
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let timestamps = StampedChunks()
        let result = try await ProcessRunner.run(script, [], timeout: 10) { data in
            timestamps.record(String(decoding: data, as: UTF8.self))
        }
        XCTAssertTrue(result.ok)
        let seen = timestamps.all
        XCTAssertGreaterThanOrEqual(seen.count, 2, "chunks should stream incrementally before exit: \(seen)")
        if let first = seen.first?.at, let last = seen.last?.at {
            XCTAssertGreaterThanOrEqual(last.timeIntervalSince(first), 0.1)
        }
    }

    func testAgentExtrasUpdateStreamsStagesAndIncludesCleanedFailureReason() async throws {
        let agy = bin.appendingPathComponent("agy")
        try """
        #!/bin/sh
        if [ "$1" = "update" ]; then
          if [ "$FAIL_AGY" = "1" ]; then
            printf '\\033[31mDownload interrupted\\033[0m\\n' >&2
            exit 3
          fi
          echo "Checking for updates..."
          echo "Found new version 1.7.0"
          echo "Downloading update..."
          echo "Extracting files..."
          echo "Verification successful"
          echo "Installing update..."
          exit 0
        fi
        echo "1.6.4"
        """.write(to: agy, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: agy.path)

        let extra = AgentExtra(id: "agy", title: "Antigravity", command: "agy", binary: agy.path, version: "1.6.4", canCheck: false)
        let recorder = SnapshotRecorder()
        try await AgentExtras.update(extra, environment: ["HOME": root.path, "PATH": bin.path], path: bin.path, onProgress: {
            recorder.add($0)
        })
        XCTAssertEqual(recorder.all.map(\.detail), [
            "Checking for updates…",
            "Found 1.7.0…",
            "Downloading 1.7.0…",
            "Extracting…",
            "Verifying…",
            "Installing…",
        ])
        XCTAssertEqual(recorder.all.last?.fraction, 0.96)

        // Failure keeps exit code "3" and attaches cleaned failure detail; SettingsSaid translates cleanly.
        do {
            try await AgentExtras.update(extra, environment: ["HOME": root.path, "PATH": bin.path, "FAIL_AGY": "1"], path: bin.path)
            XCTFail("expected exit code 3 error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("3"), error.localizedDescription)
            XCTAssertTrue(error.localizedDescription.contains("Download interrupted"), error.localizedDescription)
            XCTAssertEqual(SettingsSaid(error.localizedDescription).text, "The update failed (exit code 3): Download interrupted")
        }
    }

    func testAgentNativeUpdateStreamsOpencodePercentWhileKeepingNonCancellablePhase() async throws {
        let home = root.appendingPathComponent("home").path
        let layout = AgentLayout(home: home, appCodex: [])
        let opencodePath = layout.command(.opencode)
        try FileManager.default.createDirectory(atPath: (opencodePath as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try """
        #!/bin/sh
        if [ "$1" = "--version" ]; then
          if [ -f "$HOME/upgraded" ]; then echo "opencode v2.1.0"; else echo "opencode v2.0.24"; fi
          exit 0
        fi
        printf 'Downloading opencode\\r### 45.2%%\\r#################### 100.0%%\\nExtracting files...\\nInstalling update...\\n'
        touch "$HOME/upgraded"
        exit 0
        """.write(toFile: opencodePath, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: opencodePath)

        let install = try XCTUnwrap(AgentInventory.stable(.opencode, layout: layout, fm: .default))
        let native = AgentNative(layout: layout, environment: ["HOME": home, "PATH": "/usr/bin:/bin"])
        let phases = PhaseRecorder()
        let snapshots = SnapshotRecorder()
        try await native.update(install, to: "2.1.0", report: { phases.add($0) }, onProgress: { snapshots.add($0) })

        XCTAssertEqual(phases.all, [.updating, .checking])
        XCTAssertTrue(snapshots.all.contains(AgentUpdateSnapshot(detail: "Downloading 45%", fraction: 0.452)))
        XCTAssertTrue(snapshots.all.contains(AgentUpdateSnapshot(detail: "Downloading 100%", fraction: 1.0)))
        XCTAssertTrue(snapshots.all.contains(AgentUpdateSnapshot(detail: "Installing…", fraction: 0.96)))

        // Vendor updater phase stays `.updating` so `AgentJob.cancellable` stays false even with live fraction/detail.
        let job = AgentJob(agent: .opencode, row: "stable", source: .stable, version: "2.1.0", phase: .updating,
                           detail: "Downloading 45%", fraction: 0.452)
        XCTAssertFalse(job.cancellable)
    }

    // MARK: - 3. `checkedAt` Persistence & `AgentsBoard` Backwards Compatibility

    func testExtraCheckedAtPersistenceAndCheckSuccessVsFailure() async throws {
        let suiteName = "AgentUpdateProgressTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let t1 = Date(timeIntervalSince1970: 1_798_000_000)
        AgentExtraCheckedStore.record("agy", at: t1, defaults: defaults)
        let loaded = AgentExtraCheckedStore.load(from: defaults)
        XCTAssertEqual(loaded["agy"]?.timeIntervalSince1970 ?? 0, t1.timeIntervalSince1970, accuracy: 0.001)

        let grok = bin.appendingPathComponent("grok")
        try """
        #!/bin/sh
        if [ "$FAIL_CHECK" = "1" ]; then exit 1; fi
        echo '{"currentVersion":"1.0.92","latestVersion":"1.0.92","updateAvailable":false}'
        """.write(to: grok, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: grok.path)

        let base = AgentExtra(id: "grok", title: "Grok", command: "grok", binary: grok.path, version: "1.0.92", canCheck: true)
        let failed = await AgentExtras.check(base, environment: ["FAIL_CHECK": "1", "PATH": bin.path], path: bin.path, now: t1)
        XCTAssertNotNil(failed.problem)
        XCTAssertNil(failed.checkedAt, "failed check must not stamp checkedAt")

        let ok = await AgentExtras.check(base, environment: ["PATH": bin.path], path: bin.path, now: t1)
        XCTAssertNil(ok.problem)
        XCTAssertEqual(ok.checkedAt, t1)
        XCTAssertNil(ok.newer)
    }

    func testCodableBackwardsAndForwardsCompatibilityForBoardJobsAndExtras() throws {
        let checked = Date(timeIntervalSince1970: 1_798_200_000)
        let board = AgentsBoard(
            home: "/Users/x",
            store: "/Users/x/.local/share/agentswitch/cli",
            storeExists: true,
            agents: [],
            releases: nil,
            checking: false,
            use: [:],
            applied: [:],
            running: true,
            jobs: [
                "opencode": AgentJob(agent: .opencode, row: "stable", source: .stable, version: "2.1.0", phase: .updating,
                                     detail: "Downloading 45%", fraction: 0.452),
            ],
            pathNotes: [],
            uninstallPaths: [:],
            extras: [
                AgentExtra(id: "agy", title: "Antigravity", command: "agy", binary: "/Users/x/.local/bin/agy",
                           version: "1.6.4", canCheck: false, checkedAt: checked),
            ],
            extraJobs: [
                "agy": AgentExtraJob(id: "agy", phase: .updating, detail: "Extracting…", fraction: 0.85),
            ],
            extraChecking: ["grok"]
        )
        let roundTrip = try JSONDecoder().decode(AgentsBoard.self, from: JSONEncoder().encode(board))
        XCTAssertEqual(roundTrip, board)
        XCTAssertTrue(roundTrip.isCheckingExtra("grok"))
        XCTAssertFalse(roundTrip.isCheckingExtra("agy"))

        // Old wire payloads omitting `detail`, `fraction`, `checkedAt`, and `extraChecking` still decode cleanly.
        let legacyJSON = Data("""
        {
          "home": "/Users/x",
          "store": "/Users/x/store",
          "storeExists": false,
          "agents": [],
          "checking": false,
          "use": {},
          "applied": {},
          "running": false,
          "jobs": {
            "claude-code": {"agent": "claude-code", "row": "stable", "source": "stable", "version": "2.1.0", "phase": {"updating": {}}}
          },
          "pathNotes": [],
          "uninstallPaths": {},
          "extras": [
            {"id": "agy", "title": "Antigravity", "command": "agy", "binary": "/x/agy", "version": "1.6.4", "canCheck": false}
          ],
          "extraJobs": {
            "agy": {"id": "agy", "phase": {"updating": {}}}
          }
        }
        """.utf8)
        let decoded = try JSONDecoder().decode(AgentsBoard.self, from: legacyJSON)
        XCTAssertNil(decoded.jobs["claude-code"]?.detail)
        XCTAssertNil(decoded.jobs["claude-code"]?.fraction)
        XCTAssertNil(decoded.extras?.first?.checkedAt)
        XCTAssertNil(decoded.extraJobs?["agy"]?.detail)
        XCTAssertNil(decoded.extraJobs?["agy"]?.fraction)
        XCTAssertNil(decoded.extraChecking)
        XCTAssertFalse(decoded.isCheckingExtra("grok"))
    }

    func testAgentTextStatusAndEffectiveFractionFormatting() {
        XCTAssertEqual(AgentText.status(phase: .updating, detail: "Downloading 1.7.0…", fraction: nil), "Downloading 1.7.0…")
        XCTAssertNil(AgentText.effectiveFraction(phase: .updating, fraction: nil))

        XCTAssertEqual(AgentText.status(phase: .updating, detail: "Extracting…", fraction: 0.85), "Extracting 85%")
        XCTAssertEqual(AgentText.effectiveFraction(phase: .updating, fraction: 0.85), 0.85)

        XCTAssertEqual(AgentText.status(phase: .updating, detail: "Downloading 45%", fraction: 0.452), "Downloading 45%")
        XCTAssertEqual(AgentText.status(phase: .downloading(received: 112_000_000, total: 233_000_000), detail: nil, fraction: nil),
                       "Downloading 112 / 233 MB")
        XCTAssertEqual(AgentText.status(phase: .checking, detail: nil, fraction: nil), "Checking 98%")
    }
}

private final class StampedChunks: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [(text: String, at: Date)] = []
    func record(_ text: String) {
        lock.lock()
        items.append((text, Date()))
        lock.unlock()
    }
    var all: [(text: String, at: Date)] { lock.lock(); defer { lock.unlock() }; return items }
}

private final class SnapshotRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [AgentUpdateSnapshot] = []
    func add(_ item: AgentUpdateSnapshot) { lock.lock(); items.append(item); lock.unlock() }
    var all: [AgentUpdateSnapshot] { lock.lock(); defer { lock.unlock() }; return items }
}

private final class PhaseRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [AgentStore.Phase] = []
    func add(_ item: AgentStore.Phase) { lock.lock(); items.append(item); lock.unlock() }
    var all: [AgentStore.Phase] { lock.lock(); defer { lock.unlock() }; return items }
}
