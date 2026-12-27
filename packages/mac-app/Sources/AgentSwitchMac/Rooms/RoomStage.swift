import AgentSwitchMacCore
import AppKit
import SwiftUI

// A room's stage (2026-12-10, user #366-#368: 群里多一块浮动面板……直接做成通用舞台; daemon rooms/stage.ts): beside the talk,
// what a member or the user put up for everyone to look at — a member's browser tab, live, with the member's pointer
// where it acts; a member's terminal, its screen as it stands; a file of the shared folder, shown as it is and again as
// it changes. One at a time, chosen in the strip at its top; each says who put it up, and comes down with ×.

/// The stage beside a room's talk.
struct RoomStagePanel: View {
    #if DEBUG
    /// The design preview's: what the stage's views show in place of the service's.
    @MainActor static var demoPicture: (image: NSImage, frame: BrowserFrame, action: BrowserAction)?
    @MainActor static var demoScreen: DaemonClient.StageScreen?
    @MainActor static var demoFile: Data?
    #endif
    @Bindable var model: RoomsModel
    let room: Room
    /// Laid over the talk, the room too narrow for it beside it (lead #2926): the switch that puts it away, under it
    /// otherwise, is at the strip's end.
    var over = false
    @Environment(\.interfaceLook) private var look
    /// The strip's width and where its tabs lie in it, for the edges that fade where tabs run on past them.
    @State private var stripWidth: CGFloat = 0
    @State private var tabsFrame: CGRect = .zero

    private var shown: StageItem? {
        room.stage.first { $0.id == model.stageSelected } ?? room.stage.last
    }

    var body: some View {
        VStack(spacing: 0) {
            strip
            HairRule(color: Look.line)
            if let item = shown {
                HStack(spacing: 8) {
                    Text(item.whoPut).font(.system(size: 11.5)).foregroundStyle(Look.faint)
                    if let url = item.url, item.kind == .tab { Text(url).font(.system(size: 11.5)).foregroundStyle(Look.faint).lineLimit(1).truncationMode(.middle) }
                    if let path = item.path, item.kind == .file { Text(path).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(Look.faint).lineLimit(1).truncationMode(.middle) }
                    Spacer(minLength: 4)
                    if item.kind != .file, let terminal = item.terminal, (item.nodeId == nil || model.nodeId == nil) {
                        Button { model.openTerminal?(terminal, item.nodeId) } label: { BracketLabel(word: item.kind == .tab ? "Its Terminal" : "Take Over") }
                            .buttonStyle(BracketButtonStyle(size: 11.5))
                            .help(item.kind == .tab ? "跳到放这个标签页的成员的终端。" : "跳到这个终端，直接在里面打字。")
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 7)
                Group {
                    switch item.kind {
                    case .tab: StageTabView(item: item, room: room.room.id, client: model.client)
                    case .terminal: StageTerminalView(item: item, room: room.room.id, client: model.client)
                    case .file: StageFileView(item: item, room: room.room.id, client: model.client)
                    }
                }
                .id(item.id)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Look.panel)
    }

    /// The things on the stage, one tab each; more than the strip holds scroll, the edge they run past fading out rather
    /// than cutting one through (lead #2812: the last cut through its icon), the one shown kept in sight.
    private var strip: some View {
        HStack(spacing: 0) {
            tabStrip
            if over {
                // The room's own switch for it (`RoomView.head`), lit as it is while the stage is out.
                Button { model.stageShown = false } label: {
                    Group {
                        if look.isClassic { Image(systemName: "rectangle.righthalf.inset.filled").font(.system(size: 14)) } else { PixelIconView(icon: .side) }
                    }
                    .foregroundStyle(Color.signal)
                    .frame(width: 28, height: 24)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("收起舞台").accessibilityLabel("收起舞台")
                .padding(.trailing, 8)
            }
        }
        .frame(height: 40)
    }

    private var tabStrip: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                tabs
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.stripSpace)) } action: { tabsFrame = $0 }
            }
            .coordinateSpace(.named(Self.stripSpace))
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { stripWidth = $0 }
            .mask { fade }
            // Centred, as far as the strip goes: clear of the fading edges.
            .onChange(of: shown?.id) { _, id in if let id { withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(id, anchor: .center) } } }
            .onAppear { if let id = shown?.id { proxy.scrollTo(id, anchor: .center) } }
        }
    }

    /// Read in `onGeometryChange`'s measure, which runs off the main actor.
    private nonisolated static let stripSpace = "stageStrip"

    /// Opaque where the strip shows its tabs whole; at an edge with more past it, a fade: smooth in the classic look,
    /// in steps in the pixel one.
    private var fade: some View {
        HStack(spacing: 0) {
            edge(fading: tabsFrame.minX < -1, toward: .leading)
            Rectangle()
            edge(fading: tabsFrame.maxX > stripWidth + 1, toward: .trailing)
        }
    }

    @ViewBuilder
    private func edge(fading: Bool, toward side: HorizontalEdge) -> some View {
        let steps: [Double] = side == .leading ? [0.12, 0.4, 0.7, 1] : [1, 0.7, 0.4, 0.12]
        if !fading {
            Rectangle().frame(width: 28)
        } else if look.isClassic {
            LinearGradient(colors: side == .leading ? [.clear, .black] : [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: 28)
        } else {
            HStack(spacing: 0) { ForEach(steps.indices, id: \.self) { Rectangle().opacity(steps[$0]).frame(width: 7) } }
        }
    }

    private var tabs: some View {
        HStack(spacing: 4) {
            Text("Stage").mono(12, weight: .semibold).foregroundStyle(Look.ink).padding(.trailing, 6)
            ForEach(room.stage) { item in
                let on = item.id == shown?.id
                HStack(spacing: 5) {
                    LookGlyph(icon: Self.pixelIcon(item.kind), symbol: Self.symbol(item.kind), size: 11)
                    Text(item.title).font(.system(size: 12, weight: on ? .semibold : .regular)).lineLimit(1).frame(maxWidth: 160)
                    Button { model.stageRemove(item.id) } label: { LookGlyph(icon: .close, symbol: "xmark", size: 10) }
                        .buttonStyle(.plain).foregroundStyle(Look.faint).help("从台上撤下")
                }
                .foregroundStyle(on ? Look.ink : Look.ink2)
                .padding(.horizontal, 9).padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: look.isClassic ? Look.controlRadius : 0, style: .continuous).fill(on ? Look.raised : Color.clear))
                .overlay { if !look.isClassic && on { Rectangle().strokeBorder(Look.line, lineWidth: 1) } }
                .contentShape(Rectangle())
                .onTapGesture { model.stageSelected = item.id }
                .help("\(item.title) · \(item.whoPut)")
                .id(item.id)
            }
        }
        .padding(.horizontal, 10)
    }

    static func symbol(_ kind: StageItem.Kind) -> String {
        switch kind {
        case .tab: "globe"
        case .terminal: "terminal"
        case .file: "doc.text"
        }
    }

    static func pixelIcon(_ kind: StageItem.Kind) -> PixelIcon {
        switch kind {
        case .tab: .globe
        case .terminal: .terminalInline
        case .file: .doc
        }
    }
}

// MARK: - a tab

/// A member's tab, live: its frames as they come, the member's pointer where it acted last and a ripple as it acts.
private struct StageTabView: View {
    let item: StageItem
    let room: String
    let client: () -> DaemonClient
    @State private var picture: NSImage?
    @State private var frame: BrowserFrame?
    @State private var action: BrowserAction?
    @State private var closed = false
    @State private var title: String?

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                Color.black.opacity(0.25)
                if let picture, let frame {
                    let fit = Self.fit(CGSize(width: frame.width, height: frame.height), in: geo.size)
                    Image(nsImage: picture).resizable().interpolation(.high)
                        .frame(width: fit.width, height: fit.height)
                        .clipShape(RoundedRectangle(cornerRadius: Look.controlRadius, style: .continuous))
                        .position(x: fit.midX, y: fit.midY)
                    if let action, let box = action.box {
                        let k = fit.width / max(frame.viewportWidth, 1)
                        let rect = CGRect(x: fit.minX + box.x * k, y: fit.minY + box.y * k, width: box.width * k, height: box.height * k)
                        StagePointer(rect: rect, name: item.handle ?? "", word: action.tool)
                    }
                } else if closed {
                    Text("这个标签页已经关了。").font(.system(size: 12.5)).foregroundStyle(Look.faint).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    BrailleSpinner().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .padding(10)
        .task(id: item.id) { await follow() }
    }

    /// `size` fitted into `room`, centred.
    static func fit(_ size: CGSize, in room: CGSize) -> CGRect {
        guard size.width > 0, size.height > 0, room.width > 0, room.height > 0 else { return .zero }
        let k = min(room.width / size.width, room.height / size.height)
        let w = size.width * k, h = size.height * k
        return CGRect(x: (room.width - w) / 2, y: (room.height - h) / 2, width: w, height: h)
    }

    private func follow() async {
        #if DEBUG
        if let demo = RoomStagePanel.demoPicture { picture = demo.image; frame = demo.frame; action = demo.action; return }
        #endif
        guard let tab = item.tab else { closed = true; return }
        let stream: AsyncThrowingStream<BrowserStreamEvent, Error> = if item.nodeId != nil {
            client().stageTabStream(room: room, itemId: item.id, options: BrowserStreamOptions(fps: 6, maxWidth: 1400))
        } else {
            client().forBrowser(item.browser).tabStream(id: tab, options: BrowserStreamOptions(fps: 6, maxWidth: 1400))
        }
        do {
            for try await event in stream {
                if Task.isCancelled { return }
                switch event {
                case .frame(let f):
                    if let data = Data(base64Encoded: f.data), let image = NSImage(data: data) { picture = image; frame = f }
                case .action(let a): withAnimation(.spring(response: 0.45, dampingFraction: 0.8)) { action = a }
                case .title(let t): title = t
                case .closed: closed = true; picture = nil; return
                default: break
                }
            }
        } catch {}
    }
}

/// A member's pointer on a tab: an arrow at the middle of what it acts on, its name beside it, the element framed, and a
/// ripple each time it acts again.
private struct StagePointer: View {
    let rect: CGRect
    let name: String
    let word: String
    @State private var ripple = false

    var body: some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: Look.controlRadius / 2).strokeBorder(Color.purple.opacity(0.9), lineWidth: 2)
                .frame(width: max(rect.width, 8), height: max(rect.height, 8))
                .offset(x: rect.minX, y: rect.minY)
            Circle().strokeBorder(Color.purple.opacity(ripple ? 0 : 0.6), lineWidth: 2)
                .frame(width: ripple ? 44 : 10, height: ripple ? 44 : 10)
                .offset(x: rect.midX - (ripple ? 22 : 5), y: rect.midY - (ripple ? 22 : 5))
            HStack(alignment: .top, spacing: 3) {
                Image(systemName: "cursorarrow").font(.system(size: 17, weight: .bold)).foregroundStyle(Color.purple)
                    .shadow(color: .black.opacity(0.4), radius: 1, y: 1)
                Text(name.isEmpty ? word : "\(name) · \(Self.word(word))").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Capsule().fill(Color.purple))
                    .padding(.top, 12)
            }
            .offset(x: rect.midX - 3, y: rect.midY - 3)
        }
        .allowsHitTesting(false)
        .onAppear { withAnimation(.easeOut(duration: 0.7)) { ripple = true } }
        .onChange(of: rect) { ripple = false; withAnimation(.easeOut(duration: 0.7)) { ripple = true } }
    }

    /// The tool as a word: `点击`, `输入`, `打开`.
    static func word(_ tool: String) -> String {
        let t = tool.replacingOccurrences(of: "browser_", with: "")
        switch t {
        case "click": return "点击"
        case "type", "fill_form", "press_key": return "输入"
        case "navigate": return "打开"
        case "hover": return "悬停"
        case "select_option": return "选择"
        case "drag", "drop": return "拖动"
        default: return t
        }
    }
}

// MARK: - a terminal

/// A member's terminal: its screen as text, read every second.
private struct StageTerminalView: View {
    let item: StageItem
    let room: String
    let client: () -> DaemonClient
    @State private var screen: DaemonClient.StageScreen?
    @State private var failed: String?

    var body: some View {
        GeometryReader { geo in
            ScrollView([.vertical]) {
                Text(screen?.rows.joined(separator: "\n") ?? "")
                    .font(.system(size: fontSize(geo.size.width), design: .monospaced))
                    .foregroundStyle(Look.ink)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
            .defaultScrollAnchor(.bottom)
        }
        .background(RoundedRectangle(cornerRadius: Look.controlRadius, style: .continuous).fill(Color.black.opacity(0.35)))
        .overlay(alignment: .topTrailing) {
            if screen?.status == "exited" { Text("已结束").font(.system(size: 11)).foregroundStyle(Look.faint).padding(8) }
            else if let failed { Text(failed).font(.system(size: 11)).foregroundStyle(Color.failed).padding(8) }
        }
        .padding(10)
        .task(id: item.id) {
            #if DEBUG
            if let demo = RoomStagePanel.demoScreen { screen = demo; return }
            #endif
            while !Task.isCancelled {
                do { screen = try await client().stageScreen(item.id, in: room); failed = nil } catch { failed = "读不到它的屏幕" }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// The terminal's whole width fits.
    private func fontSize(_ width: CGFloat) -> CGFloat {
        let cols = CGFloat(max(screen?.cols ?? 80, 40))
        return min(12.5, max(8, (width - 24) / cols / 0.6))
    }
}

// MARK: - a file

/// A file of the shared folder, as it is: a picture, Markdown, or text; read again every few seconds, shown anew when it
/// changed.
private struct StageFileView: View {
    let item: StageItem
    let room: String
    let client: () -> DaemonClient
    @State private var data: Data?
    @State private var failed: String?

    private var ext: String { ((item.path ?? "") as NSString).pathExtension.lowercased() }

    var body: some View {
        Group {
            if let data {
                if ["png", "jpg", "jpeg", "gif", "webp", "heic", "tiff", "bmp"].contains(ext), let image = NSImage(data: data) {
                    Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        text(String(decoding: data.prefix(400_000), as: UTF8.self))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(14)
                    }
                }
            } else if let failed {
                Text(failed).font(.system(size: 12.5)).foregroundStyle(Look.faint).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                BrailleSpinner().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(.horizontal, 6).padding(.bottom, 8)
        .task(id: item.id) {
            #if DEBUG
            if let demo = RoomStagePanel.demoFile { data = demo; return }
            #endif
            while !Task.isCancelled {
                if let path = item.path {
                    do {
                        let fresh = try await client().roomFile(path, in: room)
                        if fresh != data { data = fresh }
                        failed = nil
                    } catch { if data == nil { failed = "这个文件读不到了。" } }
                }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    @ViewBuilder private func text(_ s: String) -> some View {
        if ext == "md" || ext == "markdown" {
            StageMarkdown(text: s)
        } else {
            Text(s).font(.system(size: 12, design: .monospaced)).foregroundStyle(Look.ink)
        }
    }
}

/// Markdown as a reader sees it: headings, lists, quotes, code blocks and paragraphs, each line's own words with their
/// emphasis and code.
private struct StageMarkdown: View {
    let text: String

    private enum Block { case heading(Int, String), bullet(String), quote(String), code(String), paragraph(String), gap }

    private var blocks: [Block] {
        var out: [Block] = []
        var code: [String]?
        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") {
                if let c = code { out.append(.code(c.joined(separator: "\n"))); code = nil } else { code = [] }
                continue
            }
            if code != nil { code!.append(raw); continue }
            if line.isEmpty { out.append(.gap); continue }
            if let n = line.firstIndex(where: { $0 != "#" }), line.hasPrefix("#"), line[n] == " " {
                out.append(.heading(line.distance(from: line.startIndex, to: n), String(line[line.index(after: n)...])))
            } else if line.hasPrefix("- ") || line.hasPrefix("* ") {
                out.append(.bullet(String(line.dropFirst(2))))
            } else if line.hasPrefix(">") {
                out.append(.quote(line.dropFirst().trimmingCharacters(in: .whitespaces)))
            } else {
                out.append(.paragraph(line))
            }
        }
        if let c = code { out.append(.code(c.joined(separator: "\n"))) }
        return out
    }

    private func inline(_ s: String) -> Text {
        Text(DispatchMarkdown.markdown(s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) ?? AttributedString(s))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                switch block {
                case .heading(let level, let s):
                    inline(s).font(.system(size: level <= 1 ? 19 : level == 2 ? 16 : 14, weight: .bold)).foregroundStyle(Look.ink).padding(.top, 4)
                case .bullet(let s):
                    HStack(alignment: .firstTextBaseline, spacing: 7) { Text("•").foregroundStyle(Look.ink2); inline(s).foregroundStyle(Look.ink) }.font(.system(size: 13))
                case .quote(let s):
                    HStack(spacing: 9) { Capsule().fill(Look.ink2.opacity(0.4)).frame(width: 2); inline(s).font(.system(size: 13)).foregroundStyle(Look.ink2) }
                        .fixedSize(horizontal: false, vertical: true)
                case .code(let s):
                    Text(s).font(.system(size: 12, design: .monospaced)).foregroundStyle(Look.ink).padding(10).frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: Look.controlRadius).fill(Color.black.opacity(0.3)))
                case .paragraph(let s):
                    inline(s).font(.system(size: 13)).foregroundStyle(Look.ink).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                case .gap:
                    Color.clear.frame(height: 2)
                }
            }
        }
    }
}
