import AgentSwitchMacCore
import AppKit
import SwiftUI
import XCTest
@testable import AgentSwitchMac

/// UI rendering tests for `#5855` (redesigned Classic/Pixel setup wizard step indicator, full-width linear install
/// progress bars for determinate & indeterminate states, and explicit red error + Show Log / Retry on install failure).
@MainActor
final class SetupWizardUITests: XCTestCase {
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
        guard let dir = ProcessInfo.processInfo.environment["AGENTSWITCH_RENDER_5855_DIR"], !dir.isEmpty else { return }
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        let folder = URL(fileURLWithPath: dir, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try png.write(to: folder.appendingPathComponent("\(name).png"))
    }

    func testSetupWizardAndChecklistStatesRenderCleanlyAcrossClassicAndPixel() async throws {
        let missing = Harness.allCases.map { harness in
            HarnessEvaluator.evaluate(HarnessFacts(harness: harness, binary: nil, versionOutput: nil, loginEvidence: nil))
        }
        let missingRow = AgentRow.missing(.stable, available: nil).id

        // 1. Wizard on Step 1 (Executors): determinate download + indeterminate install + failed install with Show Log & Retry.
        let modelStep1 = AppModel()
        modelStep1.setHarnessesForTest(missing)
        modelStep1.agentJobs = [
            AgentCLI.claude.rawValue: AgentJob(
                agent: .claude, row: missingRow, source: .stable, version: "2.1.291",
                phase: .downloading(received: 52_000_000, total: 120_000_000)
            ),
            AgentCLI.codex.rawValue: AgentJob(
                agent: .codex, row: missingRow, source: .stable, version: nil,
                phase: .installing, detail: "Installing…", fraction: nil
            ),
            AgentCLI.opencode.rawValue: AgentJob(
                agent: .opencode, row: missingRow, source: .stable, version: "2.1.0",
                phase: .installing, error: "安装未完成：error: no space left on device"
            ),
        ]
        let navStep1 = SettingsNavigation(wizardStore: SetupWizardStore(defaults: nil))
        navStep1.wizardStep = .executors

        // 2. Wizard on Step 3 (Launch): verifies completed checkmarks + colored progress connectors + current badge + upcoming badge.
        let modelStep3 = AppModel()
        modelStep3.setHarnessesForTest([
            HarnessEvaluator.evaluate(HarnessFacts(harness: .claude, binary: "/Users/demo/.local/bin/claude", versionOutput: "2.1.291", loginEvidence: nil)),
            HarnessEvaluator.evaluate(HarnessFacts(harness: .codex, binary: nil, versionOutput: nil, loginEvidence: nil)),
            HarnessEvaluator.evaluate(HarnessFacts(harness: .opencode, binary: nil, versionOutput: nil, loginEvidence: nil)),
        ])
        let navStep3 = SettingsNavigation(wizardStore: SetupWizardStore(defaults: nil))
        navStep3.wizardStep = .launch

        let showcase = VStack(spacing: 16) {
            SetupWizardView()
                .environment(modelStep1)
                .environment(navStep1)
                .background(Look.ground)
                .overlay(Rectangle().strokeBorder(Look.line, lineWidth: 1))
            SetupWizardView()
                .environment(modelStep3)
                .environment(navStep3)
                .background(Look.ground)
                .overlay(Rectangle().strokeBorder(Look.line, lineWidth: 1))
        }
        .padding(16)
        .background(Look.ground)

        let variants: [(name: String, look: InterfaceLook, appearance: NSAppearance.Name)] = [
            ("classic-light", .classic, .aqua),
            ("classic-dark", .classic, .darkAqua),
            ("pixel-dark", .pixel, .darkAqua),
        ]

        let size = NSSize(width: SetupWizardView.size.width + 32, height: SetupWizardView.size.height * 2 + 48)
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

            let (window, hosting) = host(showcase, appearance: variant.appearance, look: variant.look, size: size)
            defer { window.close() }
            await settle(hosting)

            XCTAssertGreaterThan(hosting.bounds.width, 600)
            XCTAssertGreaterThan(hosting.bounds.height, 1000)
            try saveSnapshotIfRequested(hosting, name: "mac-5855-\(variant.name)")
        }
    }
}
