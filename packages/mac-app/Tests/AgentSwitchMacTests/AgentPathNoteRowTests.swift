import AgentSwitchMacCore
import AppKit
import SwiftUI
import XCTest
@testable import AgentSwitchMac

/// Regression tests for `#5635`: Settings › Agents › Store PATH note renders a selectable monospace command bar
/// across Classic/Pixel light & dark themes and falls back cleanly when no shell command is present.
@MainActor
final class AgentPathNoteRowTests: XCTestCase {
    private func host<V: View>(_ view: V, appearance: NSAppearance.Name, size: NSSize = NSSize(width: 560, height: 220)) -> (NSWindow, NSView) {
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

    private func selectableTexts(in view: NSView) -> [String] {
        var found: [String] = []
        if RoomMessageContextBridge.isSelectableReadOnlyText(view) {
            if let tv = view as? NSTextView { found.append(tv.string) }
            else if let tf = view as? NSTextField { found.append(tf.stringValue.isEmpty ? tf.attributedStringValue.string : tf.stringValue) }
            else if let s = view.accessibilityValue() as? String { found.append(s) }
        }
        for sub in view.subviews {
            found.append(contentsOf: selectableTexts(in: sub))
        }
        return found
    }

    func testCommandBarRendersSelectableExportPathInClassicAndPixel() async throws {
        let note = #"~/.opencode/bin is not on your PATH, so new terminals don’t know opencode. Add this to your shell profile: export PATH="$HOME/.opencode/bin:$PATH""#
        let expected = #"export PATH="$HOME/.opencode/bin:$PATH""#

        for (label, look, appearance) in [
            ("classic-dark", InterfaceLook.classic, NSAppearance.Name.darkAqua),
            ("classic-light", InterfaceLook.classic, NSAppearance.Name.aqua),
            ("pixel-dark", InterfaceLook.pixel, NSAppearance.Name.darkAqua),
            ("pixel-light", InterfaceLook.pixel, NSAppearance.Name.aqua),
        ] {
            let view = Form {
                Section {
                    SettingsActionRow("Beta & Pinned", "~/.local/share/agentswitch/cli") {
                        Text("0 B").mono(12).foregroundStyle(.secondary)
                        Button("Show in Finder") {}.disabled(true)
                    }
                    AgentPathNoteRow(note: note)
                } header: {
                    SectionLabel("Store")
                }
            }
            .settingsForm()
            .environment(\.interfaceLook, look)

            let (window, hosting) = host(view, appearance: appearance)
            defer { window.close() }
            try await Task.sleep(for: .milliseconds(60))
            hosting.layoutSubtreeIfNeeded()

            let texts = selectableTexts(in: hosting)
            XCTAssertTrue(texts.contains(expected), "Expected selectable command \(expected) in \(label), got: \(texts)")
        }
    }

    func testPlainFallbackNoteRemainsSelectable() async throws {
        let plain = "Custom PATH note without shell snippet"
        let view = Form {
            Section {
                AgentPathNoteRow(note: plain)
            } header: {
                SectionLabel("Store")
            }
        }
        .settingsForm()
        .environment(\.interfaceLook, .classic)

        let (window, hosting) = host(view, appearance: .darkAqua)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(60))
        hosting.layoutSubtreeIfNeeded()

        let texts = selectableTexts(in: hosting)
        XCTAssertTrue(texts.contains(plain), "Expected fallback selectable text, got: \(texts)")
    }
}
