import AgentSwitchMacCore
import AppKit
import SwiftUI

// MARK: - colours (docs/ui-v0.md §7.3)

// Every colour is one of the pixel look's (§7.3) and, in the classic look (§8, docs/design/concepts/classic.html), the
// system's: its greys, its status colours, and the accent where the pixel look has its signal (the user: 蓝色 — the
// system's accent, blue unless it was changed in System Settings).

extension Color {
    /// The one signal color: selection, the brand mark, the primary action (and the system controls' tint).
    /// Driven by `PaletteCache` (zero `UserDefaults` reads in draw closures); falls back to `.controlAccentColor` for Classic Default.
    static let signal = Color(nsColor: NSColor(name: "AgentSwitchSignal") { appearance in
        let resolved = PaletteCache.shared.resolved(classic: InterfaceLook.current.isClassic, dark: appearance.isDark)
        return resolved.signal.map(NSColor.rgb) ?? .controlAccentColor
    })
    /// Foreground ink with highest WCAG contrast on top of `Color.signal`.
    static let onSignal = Color(nsColor: .palette(\.onFill, name: "AgentSwitchOnSignal"))
    /// The tint of the app's controls: the signal.
    static let brand = signal
    /// Status colors, only ever for status and never alone (always with a shape or a word).
    static let busy = Color(nsColor: NSColor(name: "AgentSwitchBusy") { appearance in
        let resolved = PaletteCache.shared.resolved(classic: InterfaceLook.current.isClassic, dark: appearance.isDark)
        return resolved.busy.map(NSColor.rgb) ?? .controlAccentColor
    })
    static let waiting = Color(nsColor: .palette(\.waiting, name: "AgentSwitchWaiting"))
    static let ok = Color(nsColor: .palette(\.ok, name: "AgentSwitchOK"))
    static let failed = Color(nsColor: .palette(\.failed, name: "AgentSwitchFailed"))
    /// A profile's colour (docs/profiles-v0.md §3.2): who a terminal runs as, never a state.
    static func profile(_ color: ProfileColor) -> Color {
        Color(nsColor: .dynamic(light: color.light, dark: color.dark, name: "AgentSwitchProfile\(color.title)"))
    }
    /// Waiting on the user (the old name for it).
    static let attention = waiting
    /// Faint ink: section headers, timestamps, ids, hollow squares, empty meter cells.
    static let inkDim = Color(nsColor: .palette(\.inkDim, name: "AgentSwitchInkDim"))
    /// A pixel mark's 1-pixel hard shadow.
    static let pixelShadow = Color(nsColor: .palette(\.pixelShadow, name: "AgentSwitchPixelShadow"))
}

extension NSAppearance {
    var isDark: Bool { bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }
}

extension NSColor {
    static func rgb(_ hex: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }

    static func palette(_ keyPath: KeyPath<ResolvedPalette, UInt32>, name: String) -> NSColor {
        NSColor(name: name) { appearance in
            let resolved = PaletteCache.shared.resolved(classic: InterfaceLook.current.isClassic, dark: appearance.isDark)
            return .rgb(resolved[keyPath: keyPath])
        }
    }

    static func pixelShadowValue(dark: Bool) -> NSColor {
        let resolved = PaletteCache.shared.resolved(classic: InterfaceLook.current.isClassic, dark: dark)
        return .rgb(resolved.pixelShadow)
    }

    /// A colour by the appearance (light, dark) and look: used for profile dots and non-palette accents.
    static func dynamic(light: UInt32, dark: UInt32, classicLight: UInt32? = nil, classicDark: UInt32? = nil, name: String) -> NSColor {
        NSColor(name: name) { appearance in
            let classic = InterfaceLook.current.isClassic
            return .rgb(appearance.isDark ? (classic ? classicDark ?? dark : dark) : (classic ? classicLight ?? light : light))
        }
    }
}

extension StatusLevel {
    var color: Color {
        switch self {
        case .ok: return .ok
        case .off: return .inkDim
        case .busy: return .busy
        case .warning: return .waiting
        case .error: return .failed
        }
    }
}

// MARK: - status

/// The status mark (a pixel square, the spinner while busy); the old name.
struct StatusDot: View {
    let level: StatusLevel

    var body: some View { StatusMark(level: level) }
}

/// `■ OK`: the mark and one word, the word monospaced in secondary text.
struct StatusBadge: View {
    let line: StatusLine

    var body: some View {
        HStack(spacing: 6) {
            StatusMark(level: line.level)
            Text(line.text).mono(12).foregroundStyle(.secondary)
        }
    }
}

/// A settings row: label on the left, the status (mark + text) on the right; the full text on hover.
struct StatusRow: View {
    let label: String
    let line: StatusLine

    var body: some View {
        LabeledContent(label) {
            HStack(spacing: 6) {
                StatusMark(level: line.level)
                Text(line.text).mono(12).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            }
            .help(line.text)
        }
    }
}

// MARK: - settings pages

/// A section footer: one short sentence, leading-aligned (a grouped Form puts footers on the trailing edge).
struct Footer: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A page that cannot show its content yet (daemon not running, nothing added): one line and what to do.
struct EmptyPage<Actions: View>: View {
    let title: String
    let symbol: String
    let message: String
    @ViewBuilder var actions: Actions

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: symbol)
        } description: {
            Text(message)
        } actions: {
            actions
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

extension EmptyPage where Actions == EmptyView {
    init(title: String, symbol: String, message: String) {
        self.init(title: title, symbol: symbol, message: message) { EmptyView() }
    }
}

// MARK: - helpers

enum Clipboard {
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

extension AppModel {
    /// A path with the home folder as `~`.
    func shortPath(_ path: String) -> String { DisplayPath.short(path, home: paths.userHome.path) }
    func shortPath(_ url: URL) -> String { shortPath(url.path) }
}

/// Opens a Privacy & Security pane of System Settings (the anchors are the documented x-apple.systempreferences ones).
@MainActor
func openPrivacyPane(_ anchor: String) {
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
        NSWorkspace.shared.open(url)
    }
}

/// 选择…: one folder, new folders allowed (docs/control-v0.md §2). Nil when cancelled.
@MainActor
enum FolderPanel {
    static func choose(message: String, startingAt path: String?) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = message
        if let path { panel.directoryURL = URL(fileURLWithPath: path, isDirectory: true) }
        return panel.runModal() == .OK ? panel.url : nil
    }
}

/// `ios` → `iOS`.
func platformName(_ platform: String) -> String {
    switch platform.lowercased() {
    case "ios", "iphone": return "iOS"
    case "ipados": return "iPadOS"
    case "android": return "Android"
    case "macos", "mac": return "macOS"
    default: return platform
    }
}
