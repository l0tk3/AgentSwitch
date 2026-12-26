import AgentSwitchMacCore
import AppKit
import SwiftUI
import XCTest
@testable import AgentSwitchMac

/// UI rendering & layout verification tests for `#5816` (full-width linear progress bars) & `#5817`
/// (`Check for Updates` / `Up to Date · Checked …` replacing the misleading permanent `Update` button).
@MainActor
final class AgentVersionsUITests: XCTestCase {
    private func host<V: View>(_ view: V, appearance: NSAppearance.Name, look: InterfaceLook, size: NSSize) -> (NSWindow, NSView) {
        _ = NSApplication.shared
        let root = view
            .environment(\.interfaceLook, look)
            .environment(\.onScreen, true)
            .frame(width: size.width, height: size.height, alignment: .topLeading)
        let hosting = NSHostingView(rootView: root)
        hosting.sizingOptions = []
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.appearance = NSAppearance(named: appearance)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        window.contentView = hosting
        window.setFrameOrigin(NSPoint(x: 40, y: 40))
        window.orderBack(nil)
        hosting.layoutSubtreeIfNeeded()
        return (window, hosting)
    }

    private func settle(_ view: NSView) async {
        for _ in 0..<4 {
            try? await Task.sleep(for: .milliseconds(30))
            view.needsLayout = true
            view.layoutSubtreeIfNeeded()
            view.needsDisplay = true
        }
    }

    private func saveSnapshotIfRequested(_ view: NSView, name: String) throws {
        guard let dir = ProcessInfo.processInfo.environment["AGENTSWITCH_RENDER_5816_DIR"], !dir.isEmpty else { return }
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        let folder = URL(fileURLWithPath: dir, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try png.write(to: folder.appendingPathComponent("\(name).png"))
    }

    func testAgentExtraAndStableVersionRowsRenderCleanlyAcrossClassicAndPixel() async throws {
        let model = AppModel()
        let home = "/Users/demo"
        let checkedAt = Date(timeIntervalSince1970: 1_798_245_000)

        let agyUpToDate = AgentExtra(id: "agy", title: "Antigravity", command: "agy", binary: "\(home)/.local/bin/agy",
                                     version: "1.6.4", canCheck: false, checkedAt: checkedAt)
        let agyDownloading = AgentExtraJob(id: "agy", phase: .updating, detail: "Downloading 1.7.0…", fraction: nil)
        let agyExtracting = AgentExtraJob(id: "agy", phase: .updating, detail: "Extracting…", fraction: 0.85)
        let grokUpToDate = AgentExtra(id: "grok", title: "Grok", command: "grok", binary: "\(home)/.grok/bin/grok",
                                      version: "1.0.93", latest: "1.0.93", canCheck: true, checkedAt: checkedAt)
        let grokHasUpdate = AgentExtra(id: "grok", title: "Grok", command: "grok", binary: "\(home)/.grok/bin/grok",
                                       version: "1.0.92", latest: "1.0.93", canCheck: true, checkedAt: checkedAt)

        let claudeStable = AgentInstall(agent: .claude, source: .stable, key: "stable", binary: "\(home)/.local/bin/claude",
                                        command: "claude", location: "\(home)/.local/share/claude/versions/2.1.291",
                                        version: "2.1.291", bytes: 233_000_000, channel: "latest")
        let opencodeStable = AgentInstall(agent: .opencode, source: .stable, key: "stable", binary: "\(home)/.opencode/bin/opencode",
                                          command: "opencode", location: "\(home)/.opencode/bin/opencode",
                                          version: "2.0.24", bytes: 86_000_000)
        let claudeReport = AgentReport(agent: .claude, installs: [claudeStable])
        let opencodeReport = AgentReport(agent: .opencode, installs: [opencodeStable])
        let releases = AgentReleaseInfo(
            channels: [
                "claude-code": AgentChannels(stable: "2.1.291"),
                "opencode": AgentChannels(stable: "2.1.0"),
            ],
            checkedAt: checkedAt
        )
        let claudeBoard = AgentsBoard(
            home: home, store: "\(home)/.local/share/agentswitch/cli", storeExists: true,
            agents: [claudeReport], releases: releases, checking: false,
            use: ["claude-code": "stable"], applied: ["claude-code": claudeStable.binary], running: true,
            jobs: [:], pathNotes: [], uninstallPaths: [:]
        )
        let opencodeJob = AgentJob(agent: .opencode, row: "stable", source: .stable, version: "2.1.0",
                                   phase: .updating, detail: "Downloading 45%", fraction: 0.452)
        let opencodeBoard = AgentsBoard(
            home: home, store: "\(home)/.local/share/agentswitch/cli", storeExists: true,
            agents: [opencodeReport], releases: releases, checking: false,
            use: ["opencode": "stable"], applied: ["opencode": opencodeStable.binary], running: true,
            jobs: ["opencode": opencodeJob], pathNotes: [], uninstallPaths: [:]
        )

        let showcase = Form {
            // 1. Antigravity up-to-date: `Check for Updates` + `Up to Date · Checked ...` (no misleading `Update`).
            AgentExtraSection(extra: agyUpToDate, home: home, job: nil, checking: false, check: {}, update: {})
            // 2. Antigravity downloading: indeterminate linear progress bar under full row.
            AgentExtraSection(extra: agyUpToDate, home: home, job: agyDownloading, checking: false, check: {}, update: {})
            // 3. Antigravity extracting: determinate 85% linear progress bar under full row.
            AgentExtraSection(extra: agyUpToDate, home: home, job: agyExtracting, checking: false, check: {}, update: {})
            // 4. Grok up-to-date (`Check for Updates`) and Grok update available (`Update → 1.0.93`).
            AgentExtraSection(extra: grokUpToDate, home: home, job: nil, checking: false, check: {}, update: {})
            AgentExtraSection(extra: grokHasUpdate, home: home, job: nil, checking: false, check: {}, update: {})
            // 5. Claude Code Stable up-to-date (`Up to Date · Checked ...` + `Check for Updates` + `Delete…`).
            AgentVersionSection(board: claudeBoard, report: claudeReport, delete: { _ in }, clean: {}, pin: {}, restart: {})
            // 6. OpenCode Stable streaming determinate 45% progress bar under full row.
            AgentVersionSection(board: opencodeBoard, report: opencodeReport, delete: { _ in }, clean: {}, pin: {}, restart: {})
        }
        .settingsForm()
        .environment(model)
        .background(Look.ground)

        let variants: [(name: String, look: InterfaceLook, appearance: NSAppearance.Name)] = [
            ("classic-light", .classic, .aqua),
            ("classic-dark", .classic, .darkAqua),
            ("pixel-dark", .pixel, .darkAqua),
        ]

        for variant in variants {
            let savedLook = UserDefaults.standard.string(forKey: InterfaceLook.key)
            UserDefaults.standard.set(variant.look.rawValue, forKey: InterfaceLook.key)
            InterfaceLook.forgetCache()
            PaletteColorTokens.shared.syncIfNeeded()
            defer {
                if let savedLook { UserDefaults.standard.set(savedLook, forKey: InterfaceLook.key) }
                else { UserDefaults.standard.removeObject(forKey: InterfaceLook.key) }
                InterfaceLook.forgetCache()
                PaletteColorTokens.shared.syncIfNeeded()
            }

            let height: CGFloat = variant.look.isClassic ? 1090 : 1120
            let (window, hosting) = host(showcase, appearance: variant.appearance, look: variant.look, size: NSSize(width: 620, height: height))
            defer { window.close() }
            await settle(hosting)

            XCTAssertGreaterThan(hosting.bounds.width, 500)
            XCTAssertGreaterThan(hosting.bounds.height, 700)
            try saveSnapshotIfRequested(hosting, name: "mac-5816-\(variant.name)")
        }
    }

    /// UI rendering verification for `#5867` (Antigravity & Grok one-click Install, progress bar, and failure states).
    func testAgentExtraInstallStatesRenderCleanlyAcrossClassicAndPixel() async throws {
        let model = AppModel()
        let home = "/Users/demo"
        let agyMissing = AgentExtra(id: "agy", title: "Antigravity", command: "agy", binary: nil, version: nil, canCheck: false)
        let grokMissing = AgentExtra(id: "grok", title: "Grok", command: "grok", binary: nil, version: nil, canCheck: true)
        let agyInstalling = AgentExtraJob(id: "agy", phase: .installing, detail: "Installing…", fraction: nil)
        let grokDownloading = AgentExtraJob(id: "grok", phase: .installing, detail: "Downloading 62%", fraction: 0.62)
        let agyFailed = AgentExtraJob(id: "agy", phase: .installing, error: "安装未完成（退出码 7）：curl: Failed to connect to antigravity.google")

        let showcase = Form {
            AgentExtraSection(extra: agyMissing, home: home, job: nil, checking: false, check: {}, install: {}, update: {})
            AgentExtraSection(extra: grokMissing, home: home, job: nil, checking: false, check: {}, install: {}, update: {})
            AgentExtraSection(extra: agyMissing, home: home, job: agyInstalling, checking: false, check: {}, install: {}, update: {})
            AgentExtraSection(extra: grokMissing, home: home, job: grokDownloading, checking: false, check: {}, install: {}, update: {})
            AgentExtraSection(extra: agyMissing, home: home, job: agyFailed, checking: false, check: {}, install: {}, update: {})
        }
        .settingsForm()
        .environment(model)
        .background(Look.ground)

        let variants: [(name: String, look: InterfaceLook, appearance: NSAppearance.Name)] = [
            ("classic-light", .classic, .aqua),
            ("classic-dark", .classic, .darkAqua),
            ("pixel-dark", .pixel, .darkAqua),
        ]

        for variant in variants {
            let savedLook = UserDefaults.standard.string(forKey: InterfaceLook.key)
            UserDefaults.standard.set(variant.look.rawValue, forKey: InterfaceLook.key)
            InterfaceLook.forgetCache()
            PaletteColorTokens.shared.syncIfNeeded()
            defer {
                if let savedLook { UserDefaults.standard.set(savedLook, forKey: InterfaceLook.key) }
                else { UserDefaults.standard.removeObject(forKey: InterfaceLook.key) }
                InterfaceLook.forgetCache()
                PaletteColorTokens.shared.syncIfNeeded()
            }

            let height: CGFloat = variant.look.isClassic ? 620 : 660
            let (window, hosting) = host(showcase, appearance: variant.appearance, look: variant.look, size: NSSize(width: 620, height: height))
            defer { window.close() }
            await settle(hosting)

            XCTAssertGreaterThan(hosting.bounds.width, 500)
            XCTAssertGreaterThan(hosting.bounds.height, 550)
            if let dir = ProcessInfo.processInfo.environment["AGENTSWITCH_RENDER_5867_DIR"], !dir.isEmpty {
                let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
                hosting.cacheDisplay(in: hosting.bounds, to: rep)
                let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                let folder = URL(fileURLWithPath: dir, isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try png.write(to: folder.appendingPathComponent("mac-5867-\(variant.name).png"))
            }
        }
    }
}
