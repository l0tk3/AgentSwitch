import AgentSwitchMacCore
import AppKit
import SwiftUI
import XCTest
@testable import AgentSwitchMac

/// Regression tests & real-component visual previews for `#6411`: fenced code blocks inside Chat Room messages
/// (`RoomText.segments`, `RoomMessageText`, `CodeBlockView`, `RoomHug`, and `RoomMessageContextBridge`).
@MainActor
final class RoomCodeBlockTests: XCTestCase {
    func testShownFoldsLongCodeBlocksAndPreservesFullCopyText() {
        let codeLines = (1...12).map { "echo line-\($0)" }.joined(separator: "\n")
        let segments: [RoomText.Segment] = [
            .text("前两行\n说明："),
            .code(language: "bash", text: codeLines),
            .text("结尾"),
        ]

        let folded = RoomMessageText.shown(segments, fold: 6)
        XCTAssertEqual(folded.count, 2, "trailing text beyond line budget should be omitted")
        XCTAssertEqual(folded[0], .init(segment: .text("前两行\n说明："), copyText: nil))
        guard case .code(let lang, let preview) = folded[1].segment else {
            return XCTFail("expected folded .code segment, got \(folded[1].segment)")
        }
        XCTAssertEqual(lang, "bash")
        XCTAssertEqual(preview, "echo line-1\necho line-2\necho line-3\n…")
        XCTAssertEqual(folded[1].copyText, codeLines, "Copy button on folded block must copy complete code")

        let shortSegments: [RoomText.Segment] = [.code(language: "swift", text: "let a = 1\nlet b = 2")]
        let shortFolded = RoomMessageText.shown(shortSegments, fold: 6)
        XCTAssertEqual(shortFolded, [.init(segment: .code(language: "swift", text: "let a = 1\nlet b = 2"), copyText: nil)])

        let expanded = RoomMessageText.shown(segments, fold: nil)
        XCTAssertEqual(expanded.map(\.segment), segments)
        XCTAssertTrue(expanded.allSatisfy { $0.copyText == nil })
    }

    private func makeWindow<V: View>(
        _ view: V,
        appearance: NSAppearance.Name = .aqua,
        size: NSSize = NSSize(width: 720, height: 420)
    ) -> (NSWindow, NSView) {
        _ = NSApplication.shared
        let root = view.frame(width: size.width, height: size.height, alignment: .topLeading)
        let host = NSHostingView(rootView: root)
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: size)
        host.appearance = NSAppearance(named: appearance)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: 40, y: 40))
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        return (window, host)
    }

    private func findSelectableTextViews(in view: NSView) -> [NSView] {
        (RoomMessageContextBridge.isSelectableReadOnlyText(view) ? [view] : [])
            + view.subviews.flatMap { findSelectableTextViews(in: $0) }
    }

    private func findScrollViews(in view: NSView) -> [NSScrollView] {
        ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap { findScrollViews(in: $0) }
    }

    private func findAnchors(in view: NSView) -> [RoomMessageContextAnchorView] {
        ((view as? RoomMessageContextAnchorView).map { [$0] } ?? []) + view.subviews.flatMap { findAnchors(in: $0) }
    }

    private func selectableTextString(_ view: NSView) -> String {
        if let tv = view as? NSTextView { return tv.string }
        if let tf = view as? NSTextField {
            let s = tf.stringValue
            return s.isEmpty ? tf.attributedStringValue.string : s
        }
        if let s = view.accessibilityValue() as? String { return s }
        return ""
    }

    private func mouseEvent(at pointInWindow: NSPoint, window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: .rightMouseDown,
            location: pointInWindow,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))
    }

    func testWideCodeBlockInRoomHugScrollsHorizontallyAndSupportsContextMenu() async throws {
        let wideLine = String(repeating: "swift-test-wide-column-", count: 8)
        let messageText = "先看一段代码：\n\n```swift\n// @daemon #123 literal\nlet wide = \"\(wideLine)\"\n```"
        let bubble = VStack(alignment: .leading, spacing: 4) {
            RoomMessageText(text: messageText, handles: ["daemon"], size: 13)
                .background(RoomMessageContextAnchor(active: true))
        }
        .modifier(RoomHug(max: 520))
        .padding(10)
        .background(Look.panel)
        .contextMenu {
            Button("Reply") {}
            Button("Copy Message") {}
        }
        .padding(20)
        .environment(\.interfaceLook, .classic)

        let (window, host) = makeWindow(bubble, appearance: .aqua, size: NSSize(width: 640, height: 260))
        defer { window.close() }

        for _ in 0..<40 {
            host.layoutSubtreeIfNeeded()
            let anchors = findAnchors(in: host)
            let anchorReady = !anchors.isEmpty && anchors.allSatisfy { RoomMessageContextBridge.shared.contains($0) }
            let codeReady = findSelectableTextViews(in: host).contains { selectableTextString($0).contains("swift-test-wide-column") }
            if anchorReady && codeReady && !findScrollViews(in: host).isEmpty {
                try await Task.sleep(for: .milliseconds(40))
                host.layoutSubtreeIfNeeded()
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }

        let scrollViews = findScrollViews(in: host)
        XCTAssertFalse(scrollViews.isEmpty, "wide CodeBlockView inside RoomHug must activate HorizontalPassthroughScroll")
        let innerScroll = try XCTUnwrap(scrollViews.first)
        XCTAssertLessThanOrEqual(innerScroll.frame.width, 520, "RoomHug must cap wide CodeBlockView to max width")

        let codeTextView = try XCTUnwrap(
            findSelectableTextViews(in: host).first { selectableTextString($0).contains("swift-test-wide-column") },
            "expected selectable text view inside CodeBlockView"
        )
        let centerInWindow = codeTextView.convert(NSPoint(x: min(24, codeTextView.bounds.midX), y: codeTextView.bounds.midY), to: nil)
        let event = try mouseEvent(at: centerInWindow, window: window)
        var presentedMenu: NSMenu?
        let decision = RoomMessageContextBridge.shared.handle(
            event,
            windowOverride: window,
            locationOverride: centerInWindow
        ) { menu, _, _ in
            presentedMenu = menu
        }
        XCTAssertEqual(decision, .messageMenu, "right-clicking unselected code inside CodeBlockView must show the message menu")
        XCTAssertNotNil(presentedMenu)
    }

    private func snapshot(_ view: NSView, to url: URL) throws {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        if let png = rep.representation(using: .png, properties: [:]) {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try png.write(to: url)
        }
    }

    func testRoomCodeBlockRendersCleanlyAcrossClassicLightDarkAndPixelDark() throws {
        let renderDir = ProcessInfo.processInfo.environment["AGENTSWITCH_RENDER_6411_DIR"]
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

        let mainMessage = """
        @daemon 见 #123，直接跑 ```ls``` 不误判围栏；下面代码块里的 `@daemon` 和 `#123` 保持原样：

        ```swift
        // @daemon #123 literal inside fenced code
        let endpoint = "https://api.example.com/v1/rooms/demo/messages?limit=50&include=threads&format=compact"
        print("status:", 200)
        ```

        中文宽对齐表（等宽横滚不折行）：

        ```
        ┌──────────┬──────────┬────────────────────────┐
        │ 端别     │ 状态     │ 说明                   │
        ├──────────┼──────────┼────────────────────────┤
        │ mac-app  │ 通过     │ 围栏等宽不折行横滚     │
        │ ios-app  │ 通过     │ 表格与代码块分离渲染   │
        └──────────┴──────────┴────────────────────────┘
        ```
        """

        let foldedMessage = """
        长脚本折叠预览：

        ~~~bash
        set -euo pipefail
        swift test --package-path packages/mac-app --filter RoomTablesTests
        swift test --package-path packages/mac-app --filter RoomCodeBlockTests
        swift build --package-path packages/mac-app -c release
        echo "line 5"
        echo "line 6"
        echo "line 7"
        ~~~
        """

        let handles: Set<String> = ["daemon", "mac-app"]

        func showcase(look: InterfaceLook) -> some View {
            let classic = look.isClassic
            return VStack(alignment: .leading, spacing: 14) {
                PartLabel("Chat Room Fenced Code Blocks (#6411)")

                VStack(alignment: .leading, spacing: 6) {
                    Text("@mac-app · 15:20").mono(11).foregroundStyle(Look.faint)
                    VStack(alignment: .leading, spacing: 4) {
                        RoomMessageText(text: mainMessage, handles: handles, size: classic ? 13 : 13.5)
                    }
                    .modifier(RoomHug(max: 640))
                    .padding(.horizontal, classic ? 11 : 10)
                    .padding(.vertical, classic ? 8 : 7)
                    .background(RoundedRectangle(cornerRadius: classic ? Look.cardRadius : 0, style: .continuous).fill(Look.panel))
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("@daemon · 15:21 (folded)").mono(11).foregroundStyle(Look.faint)
                    VStack(alignment: .leading, spacing: 4) {
                        RoomMessageText(text: foldedMessage, handles: handles, size: classic ? 13 : 13.5, fold: 5)
                        Text("展开全文").font(.system(size: 12)).foregroundStyle(Color.signal).padding(.top, 2)
                    }
                    .modifier(RoomHug(max: 640))
                    .padding(.horizontal, classic ? 11 : 10)
                    .padding(.vertical, classic ? 8 : 7)
                    .background(RoundedRectangle(cornerRadius: classic ? Look.cardRadius : 0, style: .continuous).fill(Look.panel))
                }
            }
            .padding(18)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Look.ground)
            .environment(\.interfaceLook, look)
            .environment(\.onScreen, true)
        }

        let cases: [(InterfaceLook, ColorScheme, NSAppearance.Name, String)] = [
            (.classic, .light, .aqua, "mac-6411-classic-light-codeblock.png"),
            (.classic, .dark, .darkAqua, "mac-6411-classic-dark-codeblock.png"),
            (.pixel, .dark, .darkAqua, "mac-6411-pixel-dark-codeblock.png"),
        ]
        for (look, scheme, appearance, filename) in cases {
            configureLook(look)
            let (win, hosting) = makeWindow(
                showcase(look: look).environment(\.colorScheme, scheme),
                appearance: appearance,
                size: NSSize(width: 700, height: 640)
            )
            defer { win.close() }
            XCTAssertGreaterThan(hosting.bounds.width, 650)
            if let renderDir { try snapshot(hosting, to: renderDir.appendingPathComponent(filename)) }
        }
    }

    func testFenceStrippedPreviewsRenderCleanlyAcrossClassicAndPixel() throws {
        let renderDir = ProcessInfo.processInfo.environment["AGENTSWITCH_RENDER_6460_DIR"]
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

        let summaries = try JSONDecoder().decode([RoomSummary].self, from: Data("""
        [{"id":"r1","name":"构建排查","topic":"","paused":false,"createdAt":1,"members":3,"faces":[],"last":{"seq":12,"from":"daemon","text":"```swift\\nlet status = 200\\n```","at":100},"unread":2,"forYou":true},
         {"id":"r2","name":"日志同步","topic":"","paused":false,"createdAt":1,"members":2,"faces":[],"last":{"seq":15,"from":"mac-app","text":"~~~bash\\nswift test --filter RoomTablesTests…","at":200},"unread":0,"forYou":false},
         {"id":"r3","name":"命令提示","topic":"","paused":false,"createdAt":1,"members":2,"faces":[],"last":{"seq":18,"from":"ios-app","text":"直接跑 ```ls``` 和 `git status`","at":300},"unread":0,"forYou":false}]
        """.utf8))
        let quoted = RoomText.quoteHead("看日志：\n```bash\n# run tests\nswift test\n```", handles: ["daemon"])

        func card(look: InterfaceLook) -> some View {
            let classic = look.isClassic
            return VStack(alignment: .leading, spacing: 12) {
                PartLabel("Single-Line Previews Without Raw Fences (#6460)")
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(summaries) { room in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("# \(room.name)").mono(12.5, weight: .semibold).foregroundStyle(Look.ink)
                            Text(DispatchMarkdown.preview(room.lastLine(you: "You")))
                                .font(.system(size: 12)).foregroundStyle(Look.ink2).lineLimit(1)
                        }
                    }
                    Divider()
                    HStack(spacing: 6) {
                        Text("Quote:").mono(11).foregroundStyle(Look.faint)
                        Text(DispatchMarkdown.preview(quoted))
                            .font(.system(size: 12)).foregroundStyle(Look.ink2).lineLimit(1)
                    }
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: classic ? Look.cardRadius : 0, style: .continuous).fill(Look.panel))
                .overlay(RoundedRectangle(cornerRadius: classic ? Look.cardRadius : 0, style: .continuous).stroke(Look.line, lineWidth: 1))
            }
            .padding(18)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Look.ground)
            .environment(\.interfaceLook, look)
        }

        let cases: [(InterfaceLook, ColorScheme, NSAppearance.Name, String)] = [
            (.classic, .light, .aqua, "mac-6460-classic-light-preview.png"),
            (.classic, .dark, .darkAqua, "mac-6460-classic-dark-preview.png"),
            (.pixel, .dark, .darkAqua, "mac-6460-pixel-dark-preview.png"),
        ]
        for (look, scheme, appearance, filename) in cases {
            configureLook(look)
            let (win, hosting) = makeWindow(
                card(look: look).environment(\.colorScheme, scheme),
                appearance: appearance,
                size: NSSize(width: 520, height: 260)
            )
            defer { win.close() }
            XCTAssertGreaterThan(hosting.bounds.width, 480)
            if let renderDir { try snapshot(hosting, to: renderDir.appendingPathComponent(filename)) }
        }
    }
}
