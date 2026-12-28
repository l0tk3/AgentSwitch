import AgentSwitchMacCore
import AppKit
import SwiftUI
import XCTest
@testable import AgentSwitchMac

private final class ScriptedTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [URLRequest] = []
    private let handler: (URLRequest) throws -> (Data, HTTPURLResponse)

    var requests: [URLRequest] { lock.withLock { _requests } }

    init(_ handler: @escaping (URLRequest) throws -> (Data, HTTPURLResponse)) {
        self.handler = handler
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try lock.withLock {
            _requests.append(request)
            return try handler(request)
        }
    }

    static func json(_ url: URL, status: Int = 200, _ body: String, headers: [String: String] = [:]) -> (Data, HTTPURLResponse) {
        (Data(body.utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!)
    }
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ initial: Value) { value = initial }
    func get() -> Value { lock.withLock { value } }
    func set(_ next: Value) { lock.withLock { value = next } }
    func withLock<R>(_ body: (inout Value) -> R) -> R { lock.withLock { body(&value) } }
}

/// Behavioral tests & real-component visual previews for `#6312` (read-only live view, auto lock-release takeover,
/// fork/openTerminalId adoption, older daemon 404 degradation, and Mac Codex -> ChatGPT handoff).
@MainActor
final class SessionElsewhereUITests: XCTestCase {
    private func sampleSession(harness: String = "codex", id: String = "sess-codex-1", title: String = "Refactor lock watcher") -> SessionSummary {
        SessionSummary(
            harness: harness,
            id: id,
            cwd: "/Users/demo/AgentSwitch",
            title: title,
            updatedAt: 1_700_000_000_000,
            active: true,
            mode: nil,
            profile: nil
        )
    }

    private func sampleTerminal(id: String = "t-codex-1", harness: String = "codex", status: String = "idle", sessionId: String? = "sess-codex-1", profileId: String? = nil) -> TerminalInfo {
        var obj: [String: Any] = [
            "id": id,
            "name": "Refactor lock watcher",
            "harness": harness,
            "cwd": "/Users/demo/AgentSwitch",
            "workdir": "/Users/demo/AgentSwitch",
            "status": status,
            "createdAt": 1_700_000_000_000
        ]
        if let sessionId { obj["agentSessionId"] = sessionId }
        if let profileId { obj["profile"] = ["id": profileId, "name": profileId] }
        let data = try! JSONSerialization.data(withJSONObject: obj)
        return try! JSONDecoder().decode(TerminalInfo.self, from: data)
    }

    private func terminalListJSON(_ terminals: [[String: Any]]) -> String {
        let payload: [String: Any] = ["terminals": terminals, "agents": ["codex", "claude-code"], "models": [:], "defaults": [:], "efforts": [:], "effortDefaults": [:]]
        let data = try! JSONSerialization.data(withJSONObject: payload)
        return String(decoding: data, as: UTF8.self)
    }

    private func waitUntil(timeout: Duration = .seconds(2), _ predicate: @escaping @MainActor () -> Bool) async {
        let start = ContinuousClock.now
        while ContinuousClock.now - start < timeout {
            if predicate() { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    // MARK: - Behavioral Tests

    func testResume409OpensReadOnlyViewThenLockReleaseTakeOverAndRaceRevert() async {
        let resumeCall = LockedBox(0)
        let elsewherePayload = LockedBox(#"{"elsewhere":null,"openTerminalId":null,"forkable":true,"checked":true}"#)
        let liveTermJSON = terminalListJSON([
            ["id": "t-taken", "name": "Refactor lock watcher", "harness": "codex", "cwd": "/Users/demo/AgentSwitch",
             "workdir": "/Users/demo/AgentSwitch", "status": "idle", "agentSessionId": "sess-codex-1", "createdAt": 1_700_000_000_000]
        ])

        let transport = ScriptedTransport { req in
            let url = req.url!
            let path = url.path
            if req.httpMethod == "POST", path == "/terminals/resume" {
                let n = resumeCall.withLock { $0 += 1; return $0 }
                if n == 1 {
                    return ScriptedTransport.json(url, status: 409, #"{"error":"会话正在ChatGPT中运行","elsewhere":{"pid":63697,"app":"ChatGPT"},"forkable":true}"#)
                }
                if n == 2 {
                    // Simulate lock race: ChatGPT re-acquired lock right as Take Over fired.
                    return ScriptedTransport.json(url, status: 409, #"{"error":"会话正在ChatGPT中运行","elsewhere":{"pid":63698,"app":"ChatGPT"},"forkable":true}"#)
                }
                return ScriptedTransport.json(url, status: 200, #"{"terminal":{"id":"t-taken","name":"Refactor lock watcher","harness":"codex","cwd":"/Users/demo/AgentSwitch","workdir":"/Users/demo/AgentSwitch","status":"idle","agentSessionId":"sess-codex-1","createdAt":1700000000000},"existing":false}"#)
            }
            if path.hasSuffix("/elsewhere") {
                return ScriptedTransport.json(url, status: 200, elsewherePayload.get())
            }
            if path.hasSuffix("/record") {
                return ScriptedTransport.json(url, status: 200, #"{"session":{"harness":"codex","id":"sess-codex-1","cwd":"/Users/demo/AgentSwitch","title":"Refactor lock watcher","updatedAt":1700000000000},"items":[],"plan":[],"more":false,"cursor":0}"#, headers: ["ETag": "\"r1\""])
            }
            if path == "/terminals" {
                return ScriptedTransport.json(url, status: 200, liveTermJSON)
            }
            return ScriptedTransport.json(url, status: 200, "{}")
        }

        let client = DaemonClient(port: 1, transport: transport)
        let model = TerminalsModel(client: { client }, defaults: nil)
        defer { model.stop() }

        let session = sampleSession()
        model.resume(session)
        await waitUntil { model.readOnlyPanes[1] != nil }

        // 409 elsewhere opens read-only live view immediately without blocking modal.
        XCTAssertNil(model.sheet)
        XCTAssertEqual(model.readOnlyPanes[1]?.state, .locked(app: "ChatGPT", pid: 63697, forkable: true, unsupported: false))
        XCTAssertEqual(model.panes[1]?.readOnly?.summary.sessionId, "sess-codex-1")

        // Poll reports lock released -> State B (`Available to take over`).
        let keep = await model.pollReadOnlyElsewhere(pane: 1)
        XCTAssertTrue(keep)
        XCTAssertEqual(model.readOnlyPanes[1]?.state, .available(forkable: true))

        // Take Over races back 409 -> smoothly reverts to State A (`locked`).
        model.takeOverReadOnly(pane: 1)
        await waitUntil { model.readOnlyPanes[1]?.state == .locked(app: "ChatGPT", pid: 63698, forkable: true, unsupported: false) && model.readOnlyActing.isEmpty }
        XCTAssertNil(model.sheet)

        // Lock releases again, Take Over succeeds -> swaps pane 1 to writable live terminal `t-taken`.
        elsewherePayload.set(#"{"elsewhere":null,"openTerminalId":null,"forkable":true,"checked":true}"#)
        _ = await model.pollReadOnlyElsewhere(pane: 1)
        XCTAssertEqual(model.readOnlyPanes[1]?.state, .available(forkable: true))
        model.takeOverReadOnly(pane: 1)
        await waitUntil { model.current?.id == "t-taken" }
        XCTAssertNil(model.readOnlyPanes[1])
        XCTAssertNil(model.panes[1]?.readOnly)
    }

    func testElsewhere404DegradesGracefullyAndOpenTerminalIdAdoptsLiveTerminal() async {
        let return404 = LockedBox(true)
        let liveTermJSON = terminalListJSON([
            ["id": "t-open-as", "name": "Live AS Terminal", "harness": "codex", "cwd": "/Users/demo/AgentSwitch",
             "workdir": "/Users/demo/AgentSwitch", "status": "idle", "agentSessionId": "sess-codex-1", "createdAt": 1_700_000_000_000]
        ])

        let transport = ScriptedTransport { req in
            let url = req.url!
            if req.httpMethod == "POST", url.path == "/terminals/resume" {
                return ScriptedTransport.json(url, status: 409, #"{"error":"会话正在ChatGPT中运行","elsewhere":{"pid":999,"app":"ChatGPT"},"forkable":true}"#)
            }
            if url.path.hasSuffix("/elsewhere") {
                if return404.get() { return ScriptedTransport.json(url, status: 404, "Not Found") }
                return ScriptedTransport.json(url, status: 200, #"{"elsewhere":null,"openTerminalId":"t-open-as","forkable":true,"checked":true}"#)
            }
            if url.path.hasSuffix("/record") {
                return ScriptedTransport.json(url, status: 200, #"{"session":{"harness":"codex","id":"sess-codex-1","cwd":"/Users/demo/AgentSwitch","title":"Refactor lock watcher","updatedAt":1700000000000},"items":[],"plan":[],"more":false,"cursor":0}"#)
            }
            if url.path == "/terminals" {
                return ScriptedTransport.json(url, status: 200, liveTermJSON)
            }
            return ScriptedTransport.json(url, status: 200, "{}")
        }

        let client = DaemonClient(port: 1, transport: transport)
        let model = TerminalsModel(client: { client }, defaults: nil)
        defer { model.stop() }

        model.openReadOnly(sampleSession(), app: "ChatGPT", pid: 100, forkable: true, in: 1)
        let keepAfter404 = await model.pollReadOnlyElsewhere(pane: 1)
        XCTAssertFalse(keepAfter404, "404 should stop /elsewhere polling")
        XCTAssertEqual(model.readOnlyPanes[1]?.state, .locked(app: "ChatGPT", pid: 100, forkable: true, unsupported: true))
        XCTAssertNil(model.panes[1]?.record.error, "404 must not show an error banner")

        // Regression (`#6331`): clicking `Try Take Over` on an older daemon and hitting 409 must keep `unsupported == true`
        // so the manual `Try Take Over` button never disappears.
        model.takeOverReadOnly(pane: 1)
        await waitUntil { model.readOnlyPanes[1]?.state == .locked(app: "ChatGPT", pid: 999, forkable: true, unsupported: true) && model.readOnlyActing.isEmpty }
        XCTAssertTrue(model.readOnlyPanes[1]?.state.isUnsupported == true)
        XCTAssertTrue(model.readOnlyPanes[1]?.state.canTakeOver == true)
        XCTAssertEqual(model.readOnlyPanes[1]?.state.takeOverLabel, "Try Take Over")

        // State C: `openTerminalId != null` automatically switches pane to the live terminal.
        return404.set(false)
        let keepAfterOpen = await model.pollReadOnlyElsewhere(pane: 1)
        XCTAssertFalse(keepAfterOpen)
        XCTAssertEqual(model.current?.id, "t-open-as")
        XCTAssertNil(model.readOnlyPanes[1])
    }

    func testForkReadOnlySendsForkTrueAndGuardsNonForkableHarnesses() async {
        let sawForkTrue = LockedBox(false)
        let resumeCalls = LockedBox(0)
        let forkedTermJSON = terminalListJSON([
            ["id": "t-forked", "name": "Forked Session", "harness": "codex", "cwd": "/Users/demo/AgentSwitch",
             "workdir": "/Users/demo/AgentSwitch", "status": "idle", "agentSessionId": "sess-codex-fork", "createdAt": 1_700_000_000_000]
        ])

        let transport = ScriptedTransport { req in
            let url = req.url!
            if req.httpMethod == "POST", url.path == "/terminals/resume" {
                resumeCalls.withLock { $0 += 1 }
                if let body = req.httpBody,
                   let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   obj["fork"] as? Bool == true {
                    sawForkTrue.set(true)
                }
                return ScriptedTransport.json(url, status: 200, #"{"terminal":{"id":"t-forked","name":"Forked Session","harness":"codex","cwd":"/Users/demo/AgentSwitch","workdir":"/Users/demo/AgentSwitch","status":"idle","agentSessionId":"sess-codex-fork","createdAt":1700000000000},"existing":false}"#)
            }
            if url.path == "/terminals" {
                return ScriptedTransport.json(url, status: 200, forkedTermJSON)
            }
            if url.path.hasSuffix("/record") {
                return ScriptedTransport.json(url, status: 200, #"{"session":{"harness":"codex","id":"sess-codex-1","cwd":"/Users/demo/AgentSwitch","title":"Refactor lock watcher","updatedAt":1700000000000},"items":[],"plan":[],"more":false,"cursor":0}"#)
            }
            return ScriptedTransport.json(url, status: 200, "{}")
        }

        let client = DaemonClient(port: 1, transport: transport)
        let model = TerminalsModel(client: { client }, defaults: nil)
        defer { model.stop() }

        // Non-forkable harness (`agy`) must ignore forkReadOnly.
        model.openReadOnly(sampleSession(harness: "agy", id: "sess-agy-1"), app: "Antigravity", pid: 77, forkable: false, in: 1)
        model.forkReadOnly(pane: 1)
        try? await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(resumeCalls.get(), 0)

        // Forkable harness (`codex`) sends `fork: true` and replaces read-only pane with live forked terminal.
        model.openReadOnly(sampleSession(harness: "codex", id: "sess-codex-1"), app: "ChatGPT", pid: 88, forkable: true, in: 1)
        model.forkReadOnly(pane: 1)
        await waitUntil { model.current?.id == "t-forked" }
        XCTAssertTrue(sawForkTrue.get())
        XCTAssertNil(model.readOnlyPanes[1])
    }

    func testChatGPTHandoffIdleExecutesImmediatelyAndBusyRequiresConfirmation() async {
        let deletedPaths = LockedBox<[String]>([])
        let failDelete = LockedBox(false)
        let emptyTerminalsJSON = terminalListJSON([])
        let transport = ScriptedTransport { req in
            let url = req.url!
            if req.httpMethod == "DELETE" {
                deletedPaths.withLock { $0.append(url.absoluteString) }
                if failDelete.get() { return ScriptedTransport.json(url, status: 500, #"{"error":"kill timeout"}"#) }
                return ScriptedTransport.json(url, status: 200, "{}")
            }
            if url.path == "/terminals" {
                return ScriptedTransport.json(url, status: 200, emptyTerminalsJSON)
            }
            if url.path == "/sessions" {
                return ScriptedTransport.json(url, status: 200, #"{"sessions":[]}"#)
            }
            return ScriptedTransport.json(url, status: 200, "{}")
        }

        let client = DaemonClient(port: 1, transport: transport)
        let model = TerminalsModel(client: { client }, defaults: nil)
        defer { model.stop() }
        var openedURLs: [URL] = []
        model.isCodexAppInstalled = { true }
        model.openExternalURL = { url in openedURLs.append(url); return true }

        // 1) Idle codex terminal: executes immediately with `?wait=1`, no confirmation sheet.
        let idle = sampleTerminal(id: "t-idle", status: "idle", sessionId: "sess-idle-1")
        XCTAssertTrue(model.canHandOffToChatGPT(idle))
        model.handOffToChatGPT(idle)
        await waitUntil { openedURLs.count == 1 }
        XCTAssertNil(model.sheet)
        XCTAssertEqual(deletedPaths.get().last, "http://127.0.0.1:1/terminals/t-idle?wait=1")
        XCTAssertEqual(openedURLs.last?.absoluteString, "codex://threads/sess-idle-1")

        // 2) Working codex terminal: prompts confirmation; cancelling performs neither DELETE nor openURL.
        let busy = sampleTerminal(id: "t-busy", status: "working", sessionId: "sess-busy-1")
        model.handOffToChatGPT(busy)
        await waitUntil { model.sheet != nil }
        XCTAssertEqual(model.sheet?.confirm, "Hand off")
        model.answerSheet(ok: false)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(deletedPaths.get().count, 1)
        XCTAssertEqual(openedURLs.count, 1)

        // 3) DELETE failure: surfaces error notice and must NOT open codex:// URL.
        failDelete.set(true)
        let failed = sampleTerminal(id: "t-fail", status: "idle", sessionId: "sess-fail-1")
        model.handOffToChatGPT(failed)
        await waitUntil { model.notice?.contains("kill timeout") == true }
        XCTAssertEqual(openedURLs.count, 1, "must not open deep link when DELETE fails")
    }

    // MARK: - Real Component Visual Previews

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

    func testReadOnlyLiveViewRendersCleanlyAcrossClassicAndPixelThemes() throws {
        let renderDir = ProcessInfo.processInfo.environment["AGENTSWITCH_RENDER_6312_DIR"]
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

        let summary = sampleSession(harness: "codex", id: "019c-preview", title: "Implement thread lock release watcher")
        let items: [RecordItem] = [
            RecordItem(id: "u1", kind: .user, at: 1_700_000_000_000, text: "Check why taking over a Codex session open in ChatGPT blocks with 409."),
            RecordItem(id: "a1", kind: .answer, at: 1_700_000_010_000, text: "ChatGPT holds `~/.codex/thread-writer-locks/<id>.lock` while the thread is active. Showing the live transcript read-only lets you follow progress immediately, fork anytime, or click **Take Over** as soon as the lock releases.")
        ]

        let cases: [(InterfaceLook, ColorScheme, NSAppearance.Name, ReadOnlyElsewhereState, String)] = [
            (.classic, .light, .aqua, .locked(app: "ChatGPT", pid: 63697, forkable: true), "mac-6312-classic-light-locked.png"),
            (.classic, .light, .aqua, .available(forkable: true), "mac-6312-classic-light-available.png"),
            (.classic, .dark, .darkAqua, .available(forkable: true), "mac-6312-classic-dark-available.png"),
            (.pixel, .dark, .darkAqua, .locked(app: "ChatGPT", pid: 63697, forkable: true), "mac-6312-pixel-dark-locked.png"),
        ]

        for (look, scheme, appearance, state, filename) in cases {
            configureLook(look)
            let client = DaemonClient(port: 1)
            let model = TerminalsModel(client: { client }, defaults: nil)
            defer { model.stop() }
            model.openReadOnly(summary, app: state.appName, pid: nil, forkable: state.canFork, in: 1)
            model.readOnlyPanes[1]?.state = state
            model.syncPanes()
            let pane = try XCTUnwrap(model.panes[1])
            pane.record.stageReadOnly(session: summary, items: items, usage: RecordUsage(model: "gpt-5.4", used: 18_400, window: 200_000, effort: "high"))

            let view = TerminalRecordPane(state: pane, model: model, focused: true)
                .environment(\.interfaceLook, look)
                .environment(\.colorScheme, scheme)
                .environment(\.onScreen, true)
            let (win, hosting) = host(view, appearance: appearance, size: NSSize(width: 680, height: 390))
            defer { win.close() }
            XCTAssertGreaterThan(hosting.bounds.width, 600)
            if let renderDir { try snapshot(hosting, to: renderDir.appendingPathComponent(filename)) }
        }
    }
}
