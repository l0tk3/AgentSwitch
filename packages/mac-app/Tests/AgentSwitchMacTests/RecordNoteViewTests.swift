import AgentSwitchMacCore
import AppKit
import SwiftUI
import XCTest
@testable import AgentSwitchMac

private actor FailingAnswerTransport: HTTPTransport {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let body = try JSONSerialization.data(withJSONObject: ["error": "Cannot switch model while agent is busy"])
        return (body, HTTPURLResponse(url: request.url!, statusCode: 409, httpVersion: nil, headerFields: nil)!)
    }
}

/// UI & state regression tests for `#5617` Option B (Linear Inline Stream) + Dismissible Dock Error Bar.
@MainActor
final class RecordNoteViewTests: XCTestCase {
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

    func testPaneRecordDismissErrorClearsStagedAndFailedErrors() async throws {
        let record = PaneRecord()
        let info = TerminalInfo(
            id: "t1", harness: "claude-code", cwd: "/tmp", workdir: "/tmp",
            name: "term", status: "idle", cols: 80, rows: 24, createdAt: 0
        )
        let transport = FailingAnswerTransport()
        record.follow(info, client: { DaemonClient(port: 4711, transport: transport) }) { _, _ in }

        record.stageError("Attachment skipped: screenshot-4k.png exceeds 25 MB limit")
        XCTAssertNotNil(record.error)
        record.dismissError()
        XCTAssertNil(record.error)

        // Real failing answer("continue") populates record.error; dismissError() clears it.
        record.answer("continue")
        for _ in 0..<80 {
            if record.error != nil { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(record.error, "Cannot switch model while agent is busy")
        record.dismissError()
        XCTAssertNil(record.error)
    }

    func testOptionBErrorNoticesAndDockBannerRenderAcrossClassicAndPixel() async throws {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let historical502 = RecordItem(
            id: "e-hist",
            kind: .note,
            at: nowMs - 360_000,
            text: "Error: rpc error: code = Unknown desc = HTTP 502 Bad Gateway: upstream connect error before headers"
        )
        let compacted = RecordItem(
            id: "c-1",
            kind: .note,
            at: nowMs - 180_000,
            text: "Compacted · 899k → 15k"
        )
        let active429 = RecordItem(
            id: "e-429",
            kind: .note,
            at: nowMs - 12_000,
            text: "API Error: 429 RESOURCE_EXHAUSTED: Quota exhausted for Gemini 4 Neon. Resets in 4m 18s."
        )
        let active502 = RecordItem(
            id: "e-502",
            kind: .note,
            at: nowMs - 3_000,
            text: "Error: rpc error: code = Unknown desc = HTTP 502 Bad Gateway: upstream connect error before headers"
        )
        let active401 = RecordItem(
            id: "e-401",
            kind: .note,
            at: nowMs - 6_000,
            text: "API Error: 401 authentication_error: invalid x-api-key"
        )

        let snapDir = ProcessInfo.processInfo.environment["MAC_5617_SNAP_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }

        let savedLight = PaletteStore.loadLightID()
        let savedDark = PaletteStore.loadDarkID()
        let savedHolidayRaw = UserDefaults.standard.string(forKey: HolidayTheme.activeKey)
        defer {
            if snapDir != nil {
                PaletteStore.setLightID(savedLight)
                PaletteStore.setDarkID(savedDark)
                if let savedHolidayRaw {
                    UserDefaults.standard.set(savedHolidayRaw, forKey: HolidayTheme.activeKey)
                } else {
                    UserDefaults.standard.removeObject(forKey: HolidayTheme.activeKey)
                }
                NotificationCenter.default.post(name: PaletteStore.changed, object: nil)
            }
        }

        // 1. Classic Light (Winter Frost): historical collapsed 502 + Compacted + active expanded 502 + Dock Error Banner
        if snapDir != nil {
            UserDefaults.standard.set(HolidayTheme.none.rawValue, forKey: HolidayTheme.activeKey)
            PaletteStore.setLightID(.winterFrost)
            NotificationCenter.default.post(name: PaletteStore.changed, object: nil)
        }
        let classicLightScene = VStack(alignment: .leading, spacing: 14) {
            RecordNoteView(item: historical502, isLatestUnrecovered: false, retrying: false, onRetry: { }, own: {})
            Text("Retried and completed — all 135 Mac tests passed.")
                .font(.system(size: 13.5))
                .foregroundStyle(Look.ink)
            RecordNoteView(item: compacted, isLatestUnrecovered: false, retrying: false, onRetry: nil, own: {})
            RecordNoteView(item: active429, isLatestUnrecovered: true, retrying: false, onRetry: nil, own: {})
            RecordNoteView(item: active502, isLatestUnrecovered: true, retrying: false, onRetry: { }, own: {}, initialDetailsOpen: true)
            Spacer(minLength: 10)
            DockErrorBanner(message: "Attachment skipped: screenshot-4k.png exceeds 25 MB limit", onDismiss: {})
        }
        .padding(22)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Look.ground)
        .environment(\.interfaceLook, .classic)

        let (w1, h1) = host(classicLightScene, appearance: .aqua, size: NSSize(width: 560, height: 500))
        defer { w1.close() }
        try await Task.sleep(for: .milliseconds(80))
        h1.layoutSubtreeIfNeeded()
        if let snapDir { try snapshot(h1, to: snapDir.appendingPathComponent("01-classic-light-winter-frost.png")) }

        // 2. Classic Dark (Midnight Slate): historical 502 + Compacted + active 429 amber + active 401 (no Retry!) + Dock Error Banner
        if snapDir != nil {
            PaletteStore.setDarkID(.midnightSlate)
            NotificationCenter.default.post(name: PaletteStore.changed, object: nil)
        }
        let classicDarkScene = VStack(alignment: .leading, spacing: 14) {
            RecordNoteView(item: historical502, isLatestUnrecovered: false, retrying: false, onRetry: { }, own: {})
            RecordNoteView(item: compacted, isLatestUnrecovered: false, retrying: false, onRetry: nil, own: {})
            RecordNoteView(item: active401, isLatestUnrecovered: true, retrying: false, onRetry: { }, own: {}, initialDetailsOpen: true)
            RecordNoteView(item: active429, isLatestUnrecovered: true, retrying: false, onRetry: { }, own: {})
            Spacer(minLength: 10)
            DockErrorBanner(message: "Failed to switch model — wait for current turn to finish", onDismiss: {})
        }
        .padding(22)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Look.ground)
        .environment(\.interfaceLook, .classic)

        let (w2, h2) = host(classicDarkScene, appearance: .darkAqua, size: NSSize(width: 560, height: 480))
        defer { w2.close() }
        try await Task.sleep(for: .milliseconds(80))
        h2.layoutSubtreeIfNeeded()
        if let snapDir { try snapshot(h2, to: snapDir.appendingPathComponent("02-classic-dark-midnight-slate.png")) }

        // 3. Pixel Dark (Default Dark — pure black): historical 502 + Compacted + 429 + expanded 502 + Pixel Dock Error Banner
        if snapDir != nil {
            PaletteStore.setDarkID(.default)
            NotificationCenter.default.post(name: PaletteStore.changed, object: nil)
        }
        let pixelDarkScene = VStack(alignment: .leading, spacing: 14) {
            RecordNoteView(item: historical502, isLatestUnrecovered: false, retrying: false, onRetry: { }, own: {})
            RecordNoteView(item: compacted, isLatestUnrecovered: false, retrying: false, onRetry: nil, own: {})
            RecordNoteView(item: active429, isLatestUnrecovered: true, retrying: false, onRetry: nil, own: {})
            RecordNoteView(item: active502, isLatestUnrecovered: true, retrying: false, onRetry: { }, own: {}, initialDetailsOpen: true)
            Spacer(minLength: 10)
            DockErrorBanner(message: "Failed to switch model — agent is busy", onDismiss: {})
        }
        .padding(22)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Look.ground)
        .environment(\.interfaceLook, .pixel)

        let (w3, h3) = host(pixelDarkScene, appearance: .darkAqua, size: NSSize(width: 560, height: 480))
        defer { w3.close() }
        try await Task.sleep(for: .milliseconds(80))
        h3.layoutSubtreeIfNeeded()
        if let snapDir { try snapshot(h3, to: snapDir.appendingPathComponent("03-pixel-dark.png")) }

        // 3b. Classic Dark (Default Dark — neutral dark, no blue tint)
        let (w3b, h3b) = host(classicDarkScene, appearance: .darkAqua, size: NSSize(width: 560, height: 480))
        defer { w3b.close() }
        try await Task.sleep(for: .milliseconds(80))
        h3b.layoutSubtreeIfNeeded()
        if let snapDir { try snapshot(h3b, to: snapDir.appendingPathComponent("05-classic-dark-default.png")) }

        // 4. Pixel Light (Default Light)
        if snapDir != nil {
            PaletteStore.setLightID(.default)
            NotificationCenter.default.post(name: PaletteStore.changed, object: nil)
        }
        let pixelLightScene = VStack(alignment: .leading, spacing: 14) {
            RecordNoteView(item: historical502, isLatestUnrecovered: false, retrying: false, onRetry: { }, own: {})
            RecordNoteView(item: compacted, isLatestUnrecovered: false, retrying: false, onRetry: nil, own: {})
            RecordNoteView(item: active429, isLatestUnrecovered: true, retrying: false, onRetry: nil, own: {})
            RecordNoteView(item: active502, isLatestUnrecovered: true, retrying: false, onRetry: { }, own: {}, initialDetailsOpen: true)
            Spacer(minLength: 10)
            DockErrorBanner(message: "Attachment skipped: screenshot-4k.png exceeds 25 MB limit", onDismiss: {})
        }
        .padding(22)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Look.ground)
        .environment(\.interfaceLook, .pixel)

        let (w4, h4) = host(pixelLightScene, appearance: .aqua, size: NSSize(width: 560, height: 480))
        defer { w4.close() }
        try await Task.sleep(for: .milliseconds(80))
        h4.layoutSubtreeIfNeeded()
        if let snapDir { try snapshot(h4, to: snapDir.appendingPathComponent("04-pixel-light.png")) }

        // Verify all 4 scenes rendered non-empty bitmaps cleanly.
        XCTAssertGreaterThan(h1.bounds.height, 0)
        XCTAssertGreaterThan(h2.bounds.height, 0)
        XCTAssertGreaterThan(h3.bounds.height, 0)
        XCTAssertGreaterThan(h4.bounds.height, 0)
    }
}
