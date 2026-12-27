import AgentSwitchMacCore
import AppKit
import SwiftUI
import XCTest
@testable import AgentSwitchMac

private actor PollingSubagentTransport: HTTPTransport {
    private var pollsBySubId: [String: Int] = [:]
    private let slowSubId: String?
    private let slowDelayNs: UInt64

    init(slowSubId: String? = nil, slowDelayMs: UInt64 = 0) {
        self.slowSubId = slowSubId
        self.slowDelayNs = slowDelayMs * 1_000_000
    }

    func pollCount(for subId: String) -> Int {
        pollsBySubId[subId] ?? 0
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = request.url!
        let parts = url.pathComponents
        guard let subIdx = parts.firstIndex(of: "subagents"), subIdx + 1 < parts.count else {
            return (Data(), HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!)
        }
        let subId = parts[subIdx + 1]
        if subId == slowSubId, slowDelayNs > 0 {
            try await Task.sleep(nanoseconds: slowDelayNs)
        }
        let count = (pollsBySubId[subId] ?? 0) + 1
        pollsBySubId[subId] = count

        if subId == "sub-poll" {
            let inm = request.value(forHTTPHeaderField: "If-None-Match")
            if count == 1 {
                let body = Data(#"{"subagent":{"id":"sub-poll","parentId":"sess-1","name":"Runner","type":"Explore","status":"running","startedAt":1000,"updatedAt":2000,"steps":1},"items":[{"id":"10","type":"user","ts":1000,"text":"Check files"}],"more":false,"cursor":0,"rev":"r1","plan":[]}"#.utf8)
                return (body, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["ETag": "e1"])!)
            } else if count == 2, inm == "e1" {
                return (Data(), HTTPURLResponse(url: url, statusCode: 304, httpVersion: nil, headerFields: ["ETag": "e1"])!)
            } else {
                let body = Data(#"{"subagent":{"id":"sub-poll","parentId":"sess-1","name":"Runner","type":"Explore","status":"done","startedAt":1000,"updatedAt":5000,"steps":2},"items":[{"id":"10","type":"user","ts":1000,"text":"Check files"},{"id":"20","type":"answer","ts":5000,"text":"All clear."}],"more":false,"cursor":0,"rev":"r2","plan":[]}"#.utf8)
                return (body, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["ETag": "e2"])!)
            }
        }

        let text = "Transcript for \(subId)"
        let body = Data("""
        {"subagent":{"id":"\(subId)","parentId":"sess-1","name":"\(subId)","type":"Explore","status":"done","startedAt":1000,"updatedAt":2000,"steps":1},"items":[{"id":"10","type":"answer","ts":2000,"text":"\(text)"}],"more":false,"cursor":0,"rev":"r1","plan":[]}
        """.utf8)
        return (body, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["ETag": "et-\(subId)"])!)
    }
}

@MainActor
final class SubagentViewerTests: XCTestCase {
    func testViewerStatePollsRunningSubagentAndStopsOnCompletion() async throws {
        let transport = PollingSubagentTransport()
        let client = DaemonClient(port: 4711, transport: transport)
        let viewer = SubagentViewerState()
        viewer.pollInterval = .milliseconds(25)

        viewer.select("sub-poll", harness: "claude-code", sessionId: "sess-1", client: { client })

        for _ in 0..<80 {
            if viewer.summary?.status == .done { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertEqual(viewer.summary?.status, .done)
        XCTAssertEqual(viewer.items.count, 2)
        XCTAssertEqual(viewer.items.last?.text, "All clear.")
        let countAtDone = await transport.pollCount(for: "sub-poll")
        XCTAssertEqual(countAtDone, 3)

        // Ensure polling stopped once status flipped to `.done`.
        try await Task.sleep(for: .milliseconds(80))
        let countLater = await transport.pollCount(for: "sub-poll")
        XCTAssertEqual(countLater, countAtDone)
        viewer.stop()
    }

    func testViewerStateSiblingSwitchDiscardsStaleSlowResponse() async throws {
        let transport = PollingSubagentTransport(slowSubId: "sub-slow", slowDelayMs: 120)
        let client = DaemonClient(port: 4711, transport: transport)
        let viewer = SubagentViewerState()

        viewer.select("sub-slow", harness: "claude-code", sessionId: "sess-1", client: { client })
        try await Task.sleep(for: .milliseconds(15))
        viewer.select("sub-fast", harness: "claude-code", sessionId: "sess-1", client: { client })

        for _ in 0..<40 {
            if viewer.items.first?.text == "Transcript for sub-fast" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        // Wait past sub-slow's completion to verify it never overwrites sub-fast.
        try await Task.sleep(for: .milliseconds(160))

        XCTAssertEqual(viewer.currentSubId, "sub-fast")
        XCTAssertEqual(viewer.items.first?.text, "Transcript for sub-fast")
        viewer.stop()
    }

    func testSidebarOpenSubagentSelectsTerminalSwitchesSimpleAndOpensModal() {
        let model = TerminalsModel(client: { DaemonClient(port: 4711) }, defaults: nil)
        let term = TerminalInfo(
            id: "term-1",
            harness: "claude-code",
            cwd: "/tmp/proj",
            workdir: "/tmp/proj",
            name: "Fix login",
            status: "working",
            cols: 80,
            rows: 24,
            createdAt: 1000,
            agentSessionId: "sess-1",
            subagents: [TerminalSubagent(id: "sub-auth", type: "code-reviewer", name: "Auth Auditor", doing: "Grep verifyToken")]
        )
        model.stage(terminals: [term], sessions: [], gits: [:], agents: ["claude-code"])
        model.setSimple(false)
        XCTAssertFalse(model.simpleMode)

        model.openSubagent("sub-auth", in: "term-1")

        XCTAssertTrue(model.simpleMode)
        XCTAssertEqual(model.focused?.record.openSubagentId, "sub-auth")
        XCTAssertEqual(model.focused?.record.openSubagentScope, .running(pinnedIds: ["sub-auth"]))
        XCTAssertEqual(model.focused?.record.runningSubagents.map(\.id), ["sub-auth"])

        // Turn scope from a timeline row preserves only that turn's item subagent IDs across modal switches.
        model.focused?.record.openTurnSubagent("sub-old", itemSubagentIds: ["sub-old"])
        XCTAssertEqual(model.focused?.record.openSubagentId, "sub-old")
        XCTAssertEqual(model.focused?.record.openSubagentScope, .turn(itemSubagentIds: ["sub-old"]))
        model.focused?.record.selectOpenSubagent("sub-nested")
        XCTAssertEqual(model.focused?.record.openSubagentId, "sub-nested")
        XCTAssertEqual(model.focused?.record.openSubagentScope, .turn(itemSubagentIds: ["sub-old"]))

        model.focused?.record.closeSubagent()
        XCTAssertNil(model.focused?.record.openSubagentId)
    }

    func testSubagentRecordSourceDisablesPictureFetchingAndNeverQueriesParentSessionImages() async throws {
        actor CountingTransport: HTTPTransport {
            private(set) var paths: [String] = []
            func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
                paths.append(request.url?.path ?? "")
                return (Data(), HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!)
            }
        }

        let transport = CountingTransport()
        let client = DaemonClient(port: 4711, transport: transport)
        let parentSource = RecordSource(harness: "claude-code", session: "sess-parent", subagentId: nil, client: { client })
        let subSource = RecordSource(harness: "claude-code", session: "sess-parent", subagentId: "sub-1", client: { client })

        XCTAssertTrue(parentSource.supportsPictures)
        XCTAssertFalse(subSource.supportsPictures)

        do {
            _ = try await subSource.picture("10", step: nil, 0)
            XCTFail("Expected DaemonError.notSupported for subagent message image")
        } catch DaemonError.notSupported(_) {
            // Expected
        }

        do {
            _ = try await subSource.picture("20", step: 0, 0)
            XCTFail("Expected DaemonError.notSupported for subagent step image")
        } catch DaemonError.notSupported(_) {
            // Expected
        }

        // Render both a subagent user item with images and an opened work step with images — zero image requests allowed.
        let imageUserItem = RecordItem(id: "u-img", kind: .user, at: 1000, text: "Check screenshot", images: 2)
        let imageWorkItem = RecordItem(
            id: "w-img",
            kind: .work,
            at: 2000,
            seconds: 3,
            steps: [
                RecordStep(kind: .read, text: "screenshot.png", images: 1),
                RecordStep(kind: .run, text: "echo ok", images: 1),
            ]
        )
        let view = VStack(alignment: .leading, spacing: 10) {
            RecordRow(
                item: imageUserItem,
                verbose: true,
                running: false,
                isLatestUnrecoveredError: false,
                retrying: false,
                onRetry: nil,
                source: subSource,
                own: {},
                showFile: { _ in },
                showChanges: {}
            )
            RecordRow(
                item: imageWorkItem,
                verbose: true,
                running: false,
                isLatestUnrecoveredError: false,
                retrying: false,
                onRetry: nil,
                source: subSource,
                own: {},
                showFile: { _ in },
                showChanges: {}
            )
        }
        .environment(\.interfaceLook, .classic)

        let (window, hosting) = host(view, appearance: .aqua, size: NSSize(width: 600, height: 320))
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(80))
        hosting.layoutSubtreeIfNeeded()

        let requestedPaths = await transport.paths
        XCTAssertTrue(
            requestedPaths.filter { $0.contains("/images/") }.isEmpty,
            "Subagent record views must never query parent session image routes: \(requestedPaths)"
        )
    }

    // MARK: - Real Component UI Render & Visual Snapshot Verification

    private func host<V: View>(_ view: V, appearance: NSAppearance.Name, size: NSSize) -> (NSWindow, NSView) {
        _ = NSApplication.shared
        let root = view.frame(width: size.width, height: size.height, alignment: .topLeading)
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

    private func snapshot(_ view: NSView, to url: URL) throws {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        if let png = rep.representation(using: .png, properties: [:]) {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try png.write(to: url)
        }
    }

    func testSubagentEntryAndOptionAModalRenderAcrossThemes() async throws {
        let renderDir = ProcessInfo.processInfo.environment["AGENTSWITCH_RENDER_5887_DIR"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }

        let savedLook = UserDefaults.standard.string(forKey: InterfaceLook.key)
        let savedLight = PaletteStore.loadLightID()
        let savedDark = PaletteStore.loadDarkID()
        let savedHoliday = UserDefaults.standard.string(forKey: HolidayTheme.activeKey)
        defer {
            if let savedLook { UserDefaults.standard.set(savedLook, forKey: InterfaceLook.key) }
            else { UserDefaults.standard.removeObject(forKey: InterfaceLook.key) }
            PaletteStore.setLightID(savedLight)
            PaletteStore.setDarkID(savedDark)
            if let savedHoliday { UserDefaults.standard.set(savedHoliday, forKey: HolidayTheme.activeKey) }
            else { UserDefaults.standard.removeObject(forKey: HolidayTheme.activeKey) }
            InterfaceLook.forgetCache()
            PaletteCache.shared.forget()
            PaletteColorTokens.shared.syncIfNeeded()
        }

        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let subagents: [SubagentSummary] = [
            SubagentSummary(
                id: "sub-research",
                parentId: "sess-login",
                name: "Codebase Researcher",
                type: "找登录入口",
                status: .done,
                startedAt: nowMs - 45_000,
                updatedAt: nowMs - 27_000,
                steps: 4,
                summary: "Located next-param drop in packages/daemon/ui/login.js:42",
                model: "Opus 5.5"
            ),
            SubagentSummary(
                id: "sub-auth",
                parentId: "sess-login",
                name: "Auth Auditor",
                type: "审计鉴权中间件",
                status: .running,
                startedAt: nowMs - 24_000,
                updatedAt: nowMs,
                steps: 6,
                summary: "Checking open-redirect validation and cookie SameSite flags",
                model: "Opus 5.5",
                activity: TerminalActivity(tool: "grep", target: "verifyToken in packages/daemon/src/")
            ),
            SubagentSummary(
                id: "sub-tests",
                parentId: "sess-login",
                name: "Test Runner",
                type: "跑登录回归测试",
                status: .running,
                startedAt: nowMs - 11_000,
                updatedAt: nowMs,
                steps: 2,
                summary: "Running daemon auth & redirect regression suite",
                model: "Sonnet 4.6",
                activity: TerminalActivity(tool: "Bash", target: "npm test -- auth.test.ts")
            ),
            SubagentSummary(
                id: "sub-nested",
                parentId: "sub-auth",
                name: "Cookie Verifier",
                type: "Explore",
                status: .done,
                startedAt: nowMs - 14_000,
                updatedAt: nowMs - 5_000,
                steps: 3,
                summary: "Confirmed HttpOnly + SameSite=Lax on session cookie",
                model: "Haiku 4.5"
            ),
        ]

        let authRecord = SubagentRecordResponse(
            subagent: subagents[1],
            items: [
                RecordItem(id: "u1", kind: .user, at: nowMs - 24_000, text: "Audit packages/daemon/src/auth.ts and session middleware for open-redirect or CSRF issues when honoring next after login."),
                RecordItem(
                    id: "w1",
                    kind: .work,
                    at: nowMs - 20_000,
                    seconds: 24,
                    steps: [
                        RecordStep(kind: .read, text: "packages/daemon/src/auth.ts (184 lines)"),
                        RecordStep(kind: .search, text: "redirectTo|Location|SameSite in packages/daemon/src"),
                        RecordStep(kind: .read, text: "packages/daemon/src/middleware/session.ts (96 lines)"),
                        RecordStep(kind: .agent, text: "Verify cookie flags", note: "Cookie Verifier", subagentId: "sub-nested"),
                    ]
                ),
                RecordItem(
                    id: "a1",
                    kind: .answer,
                    at: nowMs - 4_000,
                    text: """
                    Preliminary findings:
                    - `next` must be validated as a same-origin relative path starting with a single `/` (reject `//evil.com` and `https://...`).
                    - Session cookie already sets `HttpOnly` and `SameSite=Lax`, safe for top-level redirect.
                    - Checking token refresh path in `verifyToken` next.
                    """
                ),
            ],
            more: false,
            cursor: 0,
            rev: "r1"
        )

        let nestedRecord = SubagentRecordResponse(
            subagent: subagents[3],
            items: [
                RecordItem(id: "nu1", kind: .user, at: nowMs - 14_000, text: "Verify Set-Cookie flags across login and token refresh handlers."),
                RecordItem(
                    id: "nw1",
                    kind: .work,
                    at: nowMs - 11_000,
                    seconds: 9,
                    steps: [
                        RecordStep(kind: .read, text: "packages/daemon/src/middleware/session.ts"),
                        RecordStep(kind: .search, text: "Set-Cookie in packages/daemon/src"),
                    ]
                ),
                RecordItem(id: "na1", kind: .answer, at: nowMs - 5_000, text: "All session cookies set `HttpOnly`, `SameSite=Lax`, and `Path=/`. No regressions found."),
            ]
        )

        func makePane(openSubagentId: String?, includeNeedsYou: Bool) -> (TerminalsModel, TerminalPaneState) {
            let model = TerminalsModel(client: { DaemonClient(port: 4711) }, defaults: nil)
            let info = TerminalInfo(
                id: "term-login",
                harness: "claude-code",
                cwd: "/Users/demo/Projects/AgentSwitch",
                workdir: "/Users/demo/Projects/AgentSwitch",
                model: "claude-opus-4-5",
                mode: "auto",
                name: "修登录页的跳转",
                status: "working",
                cols: 100,
                rows: 30,
                createdAt: nowMs - 60_000,
                agentSessionId: "sess-login",
                effort: "medium"
            )
            model.stage(
                terminals: [info],
                sessions: [],
                gits: [info.workdir: FolderGit(branch: "main", changed: 0)],
                agents: ["claude-code"]
            )
            model.setSimple(true)
            model.select(info.id)
            let pane = model.focused!
            if includeNeedsYou {
                pane.session?.received(
                    event: "permission",
                    data: #"{"request":{"id":"req-1","tool":"Edit","summary":"Edit: packages/daemon/src/auth.ts"}}"#
                )
                XCTAssertEqual(pane.session?.requests.count, 1)
            }
            pane.record.stage(
                terminal: info,
                items: [
                    RecordItem(id: "m1", kind: .user, at: nowMs - 55_000, text: "排查登录跳转问题，顺便核查 auth 中间件和跑一遍回归测试"),
                    RecordItem(id: "m2", kind: .answer, at: nowMs - 50_000, text: "我并行派了 3 个子 Agent 分别排查登录入口、审计鉴权中间件和运行回归测试："),
                    RecordItem(
                        id: "m3",
                        kind: .work,
                        at: nowMs - 45_000,
                        seconds: 24,
                        steps: [
                            RecordStep(kind: .agent, text: "找登录入口", note: "Codebase Researcher", subagentId: "sub-research"),
                            RecordStep(kind: .agent, text: "审计鉴权中间件", note: "Auth Auditor", subagentId: "sub-auth"),
                            RecordStep(kind: .agent, text: "跑登录回归测试", note: "Test Runner", subagentId: "sub-tests"),
                        ]
                    ),
                    RecordItem(id: "m4", kind: .answer, at: nowMs - 10_000, text: "Codebase Researcher 已定位到 `login.js:42` 忽略了 `next` 参数，等 Auth Auditor 确认安全校验规则后一起改。"),
                ],
                plan: [],
                usage: RecordUsage(model: "Opus 5.5", used: 56_000, window: 200_000, effort: "medium"),
                mode: "auto",
                activity: nil,
                since: Date().addingTimeInterval(-24)
            )
            pane.record.stageSubagents(
                subagents,
                records: ["sub-auth": authRecord, "sub-nested": nestedRecord],
                open: openSubagentId
            )
            return (model, pane)
        }

        func configureLook(_ look: InterfaceLook) {
            UserDefaults.standard.set(look.rawValue, forKey: InterfaceLook.key)
            PaletteStore.setLightID(.default)
            PaletteStore.setDarkID(.default)
            UserDefaults.standard.set(HolidayTheme.none.rawValue, forKey: HolidayTheme.activeKey)
            InterfaceLook.forgetCache()
            PaletteCache.shared.forget()
            PaletteColorTokens.shared.syncIfNeeded()
        }

        let size = NSSize(width: 980, height: 680)

        // 1. Classic Light: main entry points (inline rows + pinned bottom running bar)
        configureLook(.classic)
        let (m1, p1) = makePane(openSubagentId: nil, includeNeedsYou: false)
        let (w1, v1) = host(
            TerminalRecordPane(state: p1, model: m1, focused: true)
                .environment(\.interfaceLook, .classic)
                .environment(\.holidayTheme, .none)
                .environment(\.onScreen, true),
            appearance: .aqua,
            size: size
        )
        defer { w1.close() }
        try await Task.sleep(for: .milliseconds(60))
        v1.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(v1.bounds.width, 0)
        if let renderDir { try snapshot(v1, to: renderDir.appendingPathComponent("mac-5887-classic-light-entry.png")) }

        // 2. Classic Light: Option A centered modal on Auth Auditor (sibling switcher + work + live footer)
        let (m2, p2) = makePane(openSubagentId: "sub-auth", includeNeedsYou: false)
        let (w2, v2) = host(
            TerminalRecordPane(state: p2, model: m2, focused: true)
                .environment(\.interfaceLook, .classic)
                .environment(\.holidayTheme, .none)
                .environment(\.onScreen, true),
            appearance: .aqua,
            size: size
        )
        defer { w2.close() }
        try await Task.sleep(for: .milliseconds(60))
        v2.layoutSubtreeIfNeeded()
        if let renderDir { try snapshot(v2, to: renderDir.appendingPathComponent("mac-5887-classic-light-modal.png")) }

        // 3. Classic Dark: Option A modal on nested child (breadcrumbs + parent Needs You banner)
        let (m3, p3) = makePane(openSubagentId: "sub-nested", includeNeedsYou: true)
        let (w3, v3) = host(
            TerminalRecordPane(state: p3, model: m3, focused: true)
                .environment(\.interfaceLook, .classic)
                .environment(\.holidayTheme, .none)
                .environment(\.onScreen, true),
            appearance: .darkAqua,
            size: size
        )
        defer { w3.close() }
        try await Task.sleep(for: .milliseconds(60))
        v3.layoutSubtreeIfNeeded()
        if let renderDir { try snapshot(v3, to: renderDir.appendingPathComponent("mac-5887-classic-dark-modal.png")) }

        // 4. Pixel Dark: Option A modal on Auth Auditor
        configureLook(.pixel)
        let (m4, p4) = makePane(openSubagentId: "sub-auth", includeNeedsYou: false)
        let (w4, v4) = host(
            TerminalRecordPane(state: p4, model: m4, focused: true)
                .environment(\.interfaceLook, .pixel)
                .environment(\.holidayTheme, .none)
                .environment(\.onScreen, true),
            appearance: .darkAqua,
            size: size
        )
        defer { w4.close() }
        try await Task.sleep(for: .milliseconds(60))
        v4.layoutSubtreeIfNeeded()
        if let renderDir { try snapshot(v4, to: renderDir.appendingPathComponent("mac-5887-pixel-dark-modal.png")) }
    }

    func testScopedModalTopBarRendersAcrossThemes() async throws {
        let renderDir = ProcessInfo.processInfo.environment["AGENTSWITCH_RENDER_5984_DIR"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }

        let savedLook = UserDefaults.standard.string(forKey: InterfaceLook.key)
        let savedLight = PaletteStore.loadLightID()
        let savedDark = PaletteStore.loadDarkID()
        let savedHoliday = UserDefaults.standard.string(forKey: HolidayTheme.activeKey)
        defer {
            if let savedLook { UserDefaults.standard.set(savedLook, forKey: InterfaceLook.key) }
            else { UserDefaults.standard.removeObject(forKey: InterfaceLook.key) }
            PaletteStore.setLightID(savedLight)
            PaletteStore.setDarkID(savedDark)
            if let savedHoliday { UserDefaults.standard.set(savedHoliday, forKey: HolidayTheme.activeKey) }
            else { UserDefaults.standard.removeObject(forKey: HolidayTheme.activeKey) }
            InterfaceLook.forgetCache()
            PaletteCache.shared.forget()
            PaletteColorTokens.shared.syncIfNeeded()
        }

        func configureLook(_ look: InterfaceLook) {
            UserDefaults.standard.set(look.rawValue, forKey: InterfaceLook.key)
            PaletteStore.setLightID(.default)
            PaletteStore.setDarkID(.default)
            UserDefaults.standard.set(HolidayTheme.none.rawValue, forKey: HolidayTheme.activeKey)
            InterfaceLook.forgetCache()
            PaletteCache.shared.forget()
            PaletteColorTokens.shared.syncIfNeeded()
        }

        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        // Session has 3 historical subagents from earlier turns + 2 currently running subagents in a parallel batch.
        let subagents: [SubagentSummary] = [
            SubagentSummary(id: "old-1", parentId: "sess-login", name: "Old Route Audit", type: "Explore", status: .done, startedAt: nowMs - 86_400_000, updatedAt: nowMs - 86_380_000, steps: 5, summary: "Audited legacy routes", model: "Opus 5.5", batchId: "batch-old"),
            SubagentSummary(id: "old-2", parentId: "sess-login", name: "Codebase Researcher", type: "Explore", status: .done, startedAt: nowMs - 3_600_000, updatedAt: nowMs - 3_582_000, steps: 4, summary: "Located next-param drop in packages/daemon/ui/login.js:42", model: "Opus 5.5", batchId: nil),
            SubagentSummary(id: "old-3", parentId: "sess-login", name: "Legacy Migration", type: "Explore", status: .done, startedAt: nowMs - 1_800_000, updatedAt: nowMs - 1_770_000, steps: 3, summary: "Checked schema", model: "Sonnet 4.6", batchId: "batch-prev"),
            SubagentSummary(id: "run-auth", parentId: "sess-login", name: "Auth Auditor", type: "审计鉴权中间件", status: .running, startedAt: nowMs - 24_000, updatedAt: nowMs, steps: 6, summary: "Checking open-redirect validation", model: "Opus 5.5", activity: TerminalActivity(tool: "grep", target: "verifyToken in packages/daemon/src/"), batchId: "batch-cur"),
            SubagentSummary(id: "run-tests", parentId: "sess-login", name: "Test Runner", type: "跑登录回归测试", status: .running, startedAt: nowMs - 11_000, updatedAt: nowMs, steps: 2, summary: "Running daemon auth regression suite", model: "Sonnet 4.6", activity: TerminalActivity(tool: "Bash", target: "npm test -- auth.test.ts"), batchId: "batch-cur"),
        ]

        let records: [String: SubagentRecordResponse] = [
            "run-auth": SubagentRecordResponse(
                subagent: subagents[3],
                items: [
                    RecordItem(id: "u1", kind: .user, at: nowMs - 24_000, text: "Audit packages/daemon/src/auth.ts and session middleware for open-redirect issues."),
                    RecordItem(id: "a1", kind: .answer, at: nowMs - 5_000, text: "Validated same-origin relative path guard for `next` and verified `SameSite=Lax` on session cookies."),
                ]
            ),
            "old-2": SubagentRecordResponse(
                subagent: subagents[1],
                items: [
                    RecordItem(id: "ou1", kind: .user, at: nowMs - 3_600_000, text: "Locate where the login page drops the next query parameter."),
                    RecordItem(id: "oa1", kind: .answer, at: nowMs - 3_582_000, text: "Found in `packages/daemon/ui/login.js:42`: form submit redirects to `/` without preserving `next`."),
                ]
            ),
        ]

        func makeScopedPane(openId: String, scope: SubagentModalScope) -> (TerminalsModel, TerminalPaneState) {
            let model = TerminalsModel(client: { DaemonClient(port: 4711) }, defaults: nil)
            let info = TerminalInfo(
                id: "term-login",
                harness: "claude-code",
                cwd: "/Users/demo/Projects/AgentSwitch",
                workdir: "/Users/demo/Projects/AgentSwitch",
                model: "claude-opus-4-5",
                mode: "auto",
                name: "修登录页的跳转",
                status: "working",
                cols: 100,
                rows: 30,
                createdAt: nowMs - 60_000,
                agentSessionId: "sess-login",
                effort: "medium"
            )
            model.stage(terminals: [info], sessions: [], gits: [info.workdir: FolderGit(branch: "main", changed: 0)], agents: ["claude-code"])
            model.setSimple(true)
            model.select(info.id)
            let pane = model.focused!
            pane.record.stage(
                terminal: info,
                items: [
                    RecordItem(id: "m1", kind: .user, at: nowMs - 55_000, text: "排查登录跳转问题并核查鉴权中间件"),
                    RecordItem(
                        id: "m2",
                        kind: .work,
                        at: nowMs - 24_000,
                        seconds: 24,
                        steps: [
                            RecordStep(kind: .agent, text: "审计鉴权中间件", note: "Auth Auditor", subagentId: "run-auth"),
                            RecordStep(kind: .agent, text: "跑登录回归测试", note: "Test Runner", subagentId: "run-tests"),
                        ]
                    ),
                ],
                plan: [],
                usage: RecordUsage(model: "Opus 5.5", used: 56_000, window: 200_000, effort: "medium"),
                mode: "auto",
                activity: nil,
                since: Date().addingTimeInterval(-24)
            )
            pane.record.stageSubagents(subagents, records: records, open: openId, scope: scope)
            return (model, pane)
        }

        let size = NSSize(width: 980, height: 680)

        // 1. Classic Light: running scope shows ONLY the 2 running tabs (excludes all 3 historical subagents).
        configureLook(.classic)
        let (m1, p1) = makeScopedPane(openId: "run-auth", scope: .running(pinnedIds: ["run-auth", "run-tests"]))
        let (w1, v1) = host(
            TerminalRecordPane(state: p1, model: m1, focused: true)
                .environment(\.interfaceLook, .classic)
                .environment(\.holidayTheme, .none)
                .environment(\.onScreen, true),
            appearance: .aqua,
            size: size
        )
        defer { w1.close() }
        try await Task.sleep(for: .milliseconds(60))
        v1.layoutSubtreeIfNeeded()
        if let renderDir { try snapshot(v1, to: renderDir.appendingPathComponent("mac-5984-classic-light-running.png")) }

        // 2. Classic Dark: single-item historical turn scope shows ONLY Codebase Researcher.
        let (m2, p2) = makeScopedPane(openId: "old-2", scope: .turn(itemSubagentIds: ["old-2"]))
        let (w2, v2) = host(
            TerminalRecordPane(state: p2, model: m2, focused: true)
                .environment(\.interfaceLook, .classic)
                .environment(\.holidayTheme, .none)
                .environment(\.onScreen, true),
            appearance: .darkAqua,
            size: size
        )
        defer { w2.close() }
        try await Task.sleep(for: .milliseconds(60))
        v2.layoutSubtreeIfNeeded()
        if let renderDir { try snapshot(v2, to: renderDir.appendingPathComponent("mac-5984-classic-dark-turn-single.png")) }

        // 3. Pixel Dark: parallel turn scope (via shared batchId) shows ONLY Auth Auditor & Test Runner.
        configureLook(.pixel)
        let (m3, p3) = makeScopedPane(openId: "run-auth", scope: .turn(itemSubagentIds: ["run-auth"]))
        let (w3, v3) = host(
            TerminalRecordPane(state: p3, model: m3, focused: true)
                .environment(\.interfaceLook, .pixel)
                .environment(\.holidayTheme, .none)
                .environment(\.onScreen, true),
            appearance: .darkAqua,
            size: size
        )
        defer { w3.close() }
        try await Task.sleep(for: .milliseconds(60))
        v3.layoutSubtreeIfNeeded()
        if let renderDir { try snapshot(v3, to: renderDir.appendingPathComponent("mac-5984-pixel-dark-turn-batch.png")) }
    }
}
