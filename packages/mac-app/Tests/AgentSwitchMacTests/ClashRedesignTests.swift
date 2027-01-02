import AppKit
import SwiftUI
import XCTest
@testable import AgentSwitchMac
@testable import AgentSwitchMacCore

/// Layout & dual-theme visual verification tests for the v1.5.36 Clash Option B v2 redesign (Classic & Pixel,
/// Light & Dark, Proxy Groups, Diagnostics, and bilingual How It Works popover).
@MainActor
final class ClashRedesignTests: XCTestCase {
    func testHowItWorksCopyMatchesBilingualSpec() {
        XCTAssertEqual(ClashHowItWorksPopover.howItWorksEN.count, 2)
        XCTAssertEqual(ClashHowItWorksPopover.goodToKnowEN.count, 4)
        XCTAssertEqual(ClashHowItWorksPopover.howItWorksZH.count, 2)
        XCTAssertEqual(ClashHowItWorksPopover.goodToKnowZH.count, 4)
    }

    func testNodeSwitchResetsInFlightFlagsAndGuardsABARace() {
        var state = ClashNodeSessionState(node: nil)
        let genA = state.generation

        // Simulate every in-flight operation running on node A (local).
        state.loaded = .demo
        state.error = "err"
        state.tunError = "tun err"
        state.controllerError = "ctrl err"
        state.togglingTun = true
        state.savingController = true
        state.fetching = true
        state.testing = [.claude, .agy]
        state.testingAll = true
        state.checking = true
        state.delays = [.claude: ["A": 100]]
        state.allDelays = ["A": 100]
        state.checked = ClashView.demoCheck
        state.editQueue.enqueue { $0.ownRules = true }
        state.inFlightMutations = 2
        let pendingSave = Task<Void, Never> { try? await Task.sleep(for: .seconds(60)) }
        state.saveTail = pendingSave

        // Same-node sync must be a no-op (preserve in-flight state and generation).
        XCTAssertFalse(state.syncNode(nil))
        XCTAssertTrue(state.isCurrent(genA))
        XCTAssertTrue(state.togglingTun)
        XCTAssertNotNil(state.saveTail)
        XCTAssertFalse(pendingSave.isCancelled)
        XCTAssertEqual(state.editQueue.count, 1)
        XCTAssertEqual(state.inFlightMutations, 2)

        // Switching A -> B resets all in-flight flags & cached state and invalidates genA.
        XCTAssertTrue(state.syncNode("mini"))
        let genB = state.generation
        XCTAssertTrue(pendingSave.isCancelled)
        XCTAssertNil(state.saveTail)
        XCTAssertTrue(state.editQueue.isEmpty)
        XCTAssertEqual(state.inFlightMutations, 0)
        XCTAssertFalse(state.isCurrent(genA))
        XCTAssertTrue(state.isCurrent(genB))
        XCTAssertNil(state.loaded)
        XCTAssertNil(state.error)
        XCTAssertNil(state.tunError)
        XCTAssertNil(state.controllerError)
        XCTAssertFalse(state.togglingTun)
        XCTAssertFalse(state.savingController)
        XCTAssertFalse(state.fetching)
        XCTAssertTrue(state.testing.isEmpty)
        XCTAssertFalse(state.testingAll)
        XCTAssertFalse(state.checking)
        XCTAssertTrue(state.delays.isEmpty)
        XCTAssertTrue(state.allDelays.isEmpty)
        XCTAssertNil(state.checked)

        // Switching B -> A increments generation again so stale genA tasks from before cannot clobber new A state.
        XCTAssertTrue(state.syncNode(nil))
        let genA2 = state.generation
        XCTAssertNotEqual(genA, genA2)
        XCTAssertFalse(state.isCurrent(genA))
        XCTAssertFalse(state.isCurrent(genB))
        XCTAssertTrue(state.isCurrent(genA2))
    }

    func testClashOptionBV2RendersInClassicAndPixelLightAndDark() throws {
        let model = AppModel()
        let shotsDir = ProcessInfo.processInfo.environment["AGENTSWITCH_CLASH_SHOTS"]
        let savedAppearance = UserDefaults.standard.object(forKey: InterfaceLook.key)
        defer {
            if let savedAppearance { UserDefaults.standard.set(savedAppearance, forKey: InterfaceLook.key) }
            else { UserDefaults.standard.removeObject(forKey: InterfaceLook.key) }
        }

        let configs: [(look: InterfaceLook, dark: Bool, prefix: String)] = [
            (.classic, false, "classic-light"),
            (.classic, true, "classic-dark"),
            (.pixel, false, "pixel-light"),
            (.pixel, true, "pixel-dark"),
        ]

        for cfg in configs {
            UserDefaults.standard.set(cfg.look.rawValue, forKey: InterfaceLook.key)
            let appearance = NSAppearance(named: cfg.dark ? .darkAqua : .aqua)

            // 1. Proxy Groups (default Option B v2 view, Antigravity selected)
            let groupsView = ClashIntegrationView(
                shown: false,
                demo: .demo,
                initialSection: .proxyGroups,
                initialGroup: .service(.agy)
            )
            .environment(model)
            .environment(\.interfaceLook, cfg.look)
            .frame(width: 1120, height: 700)
            .background(Look.ground)

            try render(groupsView, size: NSSize(width: 1120, height: 700), appearance: appearance,
                       to: shotsDir.map { URL(fileURLWithPath: $0).appendingPathComponent("clash-\(cfg.prefix)-groups.png") })

            // 1b. Proxy Groups in Edit Priority (drag-to-reorder) mode (#8595)
            let editPriorityView = ClashProxyGroupsPane(
                view: .demo,
                delays: Dictionary(uniqueKeysWithValues: ClashService.allCases.map { ($0, ClashView.demoDelays) }),
                allDelays: ClashView.demoDelays,
                testing: [],
                testingAll: false,
                checkRows: ClashView.demoCheck,
                checking: false,
                actions: ClashActions(),
                openSubscriptions: {},
                openDiagnostics: {},
                selectedTab: .constant(.service(.agy)),
                initialEditingPriority: true
            )
            .environment(model)
            .environment(\.interfaceLook, cfg.look)
            .frame(width: 920, height: 640)
            .background(Look.ground)

            try render(editPriorityView, size: NSSize(width: 920, height: 640), appearance: appearance,
                       to: shotsDir.map { URL(fileURLWithPath: $0).appendingPathComponent("clash-\(cfg.prefix)-edit-priority.png") })

            // 2. Diagnostics (Routing Check + Controller Connection)
            if !cfg.dark {
                let diagView = ClashIntegrationView(
                    shown: false,
                    demo: .demo,
                    initialSection: .diagnostics
                )
                .environment(model)
                .environment(\.interfaceLook, cfg.look)
                .frame(width: 1120, height: 700)
                .background(Look.ground)

                try render(diagView, size: NSSize(width: 1120, height: 700), appearance: appearance,
                           to: shotsDir.map { URL(fileURLWithPath: $0).appendingPathComponent("clash-\(cfg.prefix)-diagnostics.png") })

                // 3. How It Works popover (EN default + ZH)
                let helpEN = ClashHowItWorksPopover(initialLanguage: .en)
                    .environment(\.interfaceLook, cfg.look)
                try render(helpEN, size: NSSize(width: 460, height: 600), appearance: appearance,
                           to: shotsDir.map { URL(fileURLWithPath: $0).appendingPathComponent("clash-\(cfg.prefix)-how-en.png") })

                if cfg.look == .classic {
                    let helpZH = ClashHowItWorksPopover(initialLanguage: .zh)
                        .environment(\.interfaceLook, cfg.look)
                    try render(helpZH, size: NSSize(width: 460, height: 560), appearance: appearance,
                               to: shotsDir.map { URL(fileURLWithPath: $0).appendingPathComponent("clash-\(cfg.prefix)-how-zh.png") })
                }
            }
        }
    }

    private func render<V: View>(_ view: V, size: NSSize, appearance: NSAppearance?, to file: URL?) throws {
        let host = NSHostingView(rootView: view)
        host.appearance = appearance
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = appearance
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.bounds.width, 0)
        XCTAssertGreaterThan(host.bounds.height, 0)

        if let file {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try data.write(to: file)
        }
        window.close()
    }
}
