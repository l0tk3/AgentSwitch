import AgentSwitchMacCore
import SwiftUI

/// The status bar (docs/dispatch-v0.md §1, 左侧图标栏与整窗状态栏; demo `implemented/window-bars.html`, proposal B,
/// 2026-10-03): 24 pt across the whole window, under the rail and the page, a solid edge above it. Its left is the app's
/// and the same on every page: `«` / `»`, which puts the rail away and brings it back (2026-10-05, RailToggle); the service (a green square and `Service`; a red one and `Service Down`,
/// the full line under the pointer) and the phones online. Its right is the page's: the terminal on screen (agent and
/// model, permission mode, where its size is, and the lock — Encrypt & Send), the browser tab's hold (what was the
/// Browser page's footer) and, last, the page's zoom (`−` `100%` `+`, 2026-10-03, BrowserZoomItems), how the dispatch
/// stands. Short monospaced words in the secondary ink. Nothing in it is only here (HIG: a window's bottom
/// edge may be out of sight): ⌘⇧V and the terminal list's menu seal a reply, ⌘⇧T takes a tab over and hands it back,
/// ⌘+ and ⌘− zoom. The words are MainStatus (MacCore).
struct MainStatusBar: View {
    let state: MainWindowState
    let head: TerminalHead
    let model: AppModel
    let browser: BrowserPageModel?
    /// The Files column: what is selected in it, said first among the page's words (files-v0 §8 demo).
    var files: FilesColumn?
    let seal: () -> Void
    @Environment(\.interfaceLook) private var look

    /// 26 pt since 2026-10-05 (24 before): its words at the bar's 12 pt and its buttons the bar's own size — the two
    /// bars on one ruler (demo `docs/design/concepts/bars.html`).
    static let height: CGFloat = 26
    /// The classic look's: its words and the `»` stand clear of the window's large round corners of macOS 26 and later
    /// (user #684: 最下面的地栏在新版 mac 上还是显得很局促（两边的字）和图标).
    static let classicHeight: CGFloat = 34

    var body: some View {
        HStack(spacing: 14) {
            // The app's words keep their room: a long line on the right (a note, what an agent waits for) gives way.
            HStack(spacing: 14) {
                // `«` / `»`: the rail put away or brought back, under the rail's middle whether it is there or not.
                RailToggle(state: state)
                service
                if let phones = MainStatus.phones(model.devicesKnown ? model.devices : nil, online: model.remote?.onlineDevices,
                                                  remoteEnabled: model.remoteEnabled) {
                    statusRule
                    Text(phones)
                }
            }
            .fixedSize()
            .layoutPriority(2)
            Spacer(minLength: 12)
            if let files, files.open, !files.selection.isEmpty {
                Text(files.selection.count == 1 ? "1 Selected" : "\(files.selection.count) Selected · \(FilesText.size(files.selectedSize, short: false))")
                    .fixedSize()
                    .layoutPriority(1)
                if hasPageStatus { statusRule }
            }
            switch state.page {
            case .terminals:
                if let context = head.shown { TerminalStatusItems(context: context, seal: seal) }
            case .browser:
                if let browser {
                    // Tabs with windows of their own are held, sized and zoomed in their windows (docs/browser-v0.md §7.2).
                    if !browser.windows {
                        BrowserHoldItems(model: browser)
                        BrowserZoomItems(model: browser)
                    }
                    // Whose browser it is, when it is a profile's own (docs/profiles-v0.md §5.3).
                    if let own = browser.ownBrowser { Text(own).foregroundStyle(Look.ink) }
                    // Last: the engine's word and the browser's identity, which opens its box (docs/browser-v0.md §7.2).
                    BrowserIdentityItems(model: browser.identity)
                }
            case .clash:
                EmptyView()
            case .rooms:
                statusList(state.roomsStatus)
            case .dispatch:
                statusList(state.deskStatus)
            }
        }
        .mono(12)
        .foregroundStyle(Look.ink2)
        .lineLimit(1)
        .padding(.leading, look.isClassic ? RailToggle.classicLeading : RailToggle.pixelLeading)
        // Clear of the window's rounded corner (user #625: 右下角的文字和圆角配合的不和谐; #684).
        .padding(.trailing, look.isClassic ? 28 : 16)
        .padding(.bottom, look.isClassic ? 3 : 0)
    }

    private var statusRule: some View {
        HairRule(color: Look.line, vertical: true).frame(height: 11)
    }

    private var hasPageStatus: Bool {
        switch state.page {
        case .terminals: head.shown != nil
        case .browser: browser != nil
        case .clash: false
        case .rooms: !state.roomsStatus.isEmpty
        case .dispatch: !state.deskStatus.isEmpty
        }
    }

    @ViewBuilder
    private func statusList(_ items: [String]) -> some View {
        ForEach(Array(items.enumerated()), id: \.offset) { index, item in
            if index > 0 { statusRule }
            Text(ClassicWords.phrase(item, in: look))
                .truncationMode(.tail)
                .layoutPriority(index == items.count - 1 ? 1 : 0)
        }
    }

    /// `■ Service`: green while the service answers, red with the trouble while it does not.
    private var service: some View {
        let word = MainStatus.service(StatusText.service(model.daemonState, ready: model.daemonReady))
        let color: Color = switch word.tone {
        case .ok: .ok
        case .busy: .busy
        case .failed: .failed
        }
        return HStack(spacing: 6) {
            PixelSprite(rows: PixelArt.square, pixel: 2, color: color)
            Text(ClassicWords.word(word.text, in: look)).foregroundStyle(word.tone == .failed ? Color.failed : Look.ink2)
        }
        .help(model.daemonLine.text)
    }
}

/// `ID 56967b93`: the device Claude Code says it is, a click copies the whole of it.
private struct DeviceItem: View {
    let device: String
    @State private var hovering = false
    @State private var copied = false

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(device, forType: .string)
            copied = true
            Task { try? await Task.sleep(for: .seconds(1.2)); copied = false }
        } label: {
            Text(copied ? "Copied" : DeviceID.label(device)).monospacedDigit().foregroundStyle(hovering ? Color.signal : Look.ink2)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(DeviceID.help(device))
        .accessibilityLabel("Device ID \(DeviceID.short(device))")
    }
}

/// The terminal on screen: `✱ claude · Opus 5.5  bypass  On Mac · 139×46  🔒` — the agent's mark and model, the
/// permission mode, where its size is and its grid, and the lock that opens the sealed reply's box under the terminal
/// (the bar that was there, ⌘⇧V); the lock is dimmed while the terminal has ended.
struct TerminalStatusItems: View {
    let context: TerminalContext
    let seal: () -> Void
    private static let sealOffered = false
    @State private var hovering = false
    @Environment(\.interfaceLook) private var look

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 7) {
                AgentSprite(harness: context.harness)
                if context.running, let color = context.profileColor { ProfileDot(color: color) }
                Text(context.agent(in: look)).truncationMode(.tail)
            }
            .layoutPriority(0)
            if let mode = context.mode {
                HairRule(color: Look.line, vertical: true).frame(height: 11)
                Text(ClassicWords.word(mode, in: look)).fixedSize().layoutPriority(1)
            }
            HairRule(color: Look.line, vertical: true).frame(height: 11)
            Text(context.size(in: look)).fixedSize().layoutPriority(1)
            // The device Claude Code says it is here (docs/profiles-v0.md §3.5): its first digits; the whole of it on
            // hover, and copied by a click.
            if let device = context.device {
                HairRule(color: Look.line, vertical: true).frame(height: 11)
                DeviceItem(device: device).fixedSize().layoutPriority(0)
            }
            // The lock (Encrypt & Send) is gone with the gate from terminals (docs/profiles-v0.md §8, 2026-10-08: a
            // terminal's reply is typed as written). Its place is the browser's, when profiles bring one.
            if Self.sealOffered { Button(action: seal) {
                Group {
                    if look.isClassic {
                        // The bar's buttons' size and weight.
                        Image(systemName: "lock").font(.system(size: 12.5, weight: .regular))
                            .foregroundStyle(!context.running ? Look.line : hovering ? Color.signal : Look.ink2)
                    } else {
                        PixelSprite(rows: PixelArt.lock, pixel: 2, color: !context.running ? Look.line : hovering ? Color.signal : Look.ink2,
                                    strength: !context.running ? 0.28 : hovering ? 1 : 0.85, shadow: false)
                    }
                }
                .frame(width: look.isClassic ? 26 : 28, height: 22)
                .background(RoundedRectangle(cornerRadius: look.isClassic ? Look.controlRadius : 0, style: .continuous).fill(Look.hover.opacity(context.running && hovering ? 1 : 0)))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!context.running)
            .onHover { hovering = $0 }
            .help(look.isClassic ? "Encrypt & Send (⌘⇧V)：密码与令牌在发送前加密，agent 仅接收密文。" : "Encrypt & Send ⌘⇧V：密码与令牌在发送前加密，agent 仅接收密文。")
            .accessibilityLabel("Encrypt & Send")
            }
        }
    }
}
