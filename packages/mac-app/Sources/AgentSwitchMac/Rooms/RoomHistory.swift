import AgentSwitchMacCore
import AppKit
import SwiftUI

// A room's history looked through (user #554): its pictures paged with ‹ ›, and its messages narrowed by member and
// time, or to the answers of one message.

/// A span of time the search keeps to.
enum RoomSpan: Hashable {
    case any, hour, today, day, week
    case custom(from: Date, to: Date)

    static let presets: [RoomSpan] = [.any, .hour, .today, .day, .week]

    var title: String {
        switch self {
        case .any: "Any Time"
        case .hour: "Last Hour"
        case .today: "Today"
        case .day: "Last 24 Hours"
        case .week: "Last 7 Days"
        case .custom(let from, let to): "\(Self.stamp(from)) – \(Self.stamp(to))"
        }
    }

    /// Its start and end; nil where it is open.
    func range(now: Date, calendar: Calendar = .current) -> (Date?, Date?) {
        switch self {
        case .any: (nil, nil)
        case .hour: (now.addingTimeInterval(-3600), nil)
        case .today: (calendar.startOfDay(for: now), nil)
        case .day: (now.addingTimeInterval(-86_400), nil)
        case .week: (now.addingTimeInterval(-7 * 86_400), nil)
        case .custom(let from, let to): (min(from, to), max(from, to))
        }
    }

    private static func stamp(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f.string(from: date)
    }
}

/// The search's narrowing, beside its field: whose words, when, and the answers to one message when that is asked.
struct RoomSearchFilters: View {
    /// What the user is called on this page's node (audit #1069).
    @Environment(\.youWord) var youWord
    @Bindable var model: RoomsModel
    let room: Room
    @State private var custom = false
    @State private var from = Date().addingTimeInterval(-3600)
    @State private var to = Date()

    var body: some View {
        HStack(spacing: 8) {
            if let n = model.searchReplies {
                chip("回复 #\(n)") { model.searchReplies = nil }
            }
            Menu {
                Button("Anyone") { model.searchFrom = nil }
                Divider()
                ForEach(room.seats.filter { seat in seat.here || room.messages.contains { $0.from == seat.handle } }) { seat in
                    Button(seat.isUser ? youWord : "@\(seat.handle)") { model.searchFrom = seat.handle }
                }
            } label: {
                Text(model.searchFrom.map { $0 == Room.you ? youWord : "@\($0)" } ?? "Anyone").font(.system(size: 12.5))
            }
            .menuStyle(.borderlessButton).fixedSize()
            .help("只看某一个人的发言")
            Menu {
                ForEach(RoomSpan.presets, id: \.self) { span in Button(span.title) { model.searchSpan = span } }
                Divider()
                Button("Custom…") { custom = true }
            } label: {
                Text(model.searchSpan.title).font(.system(size: 12.5))
            }
            .menuStyle(.borderlessButton).fixedSize()
            .help("只看一段时间内的消息")
            .popover(isPresented: $custom, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 10) {
                    DatePicker("From", selection: $from)
                    DatePicker("To", selection: $to)
                    HStack {
                        Spacer()
                        Button("Cancel") { custom = false }
                        Button("Apply") { model.searchSpan = .custom(from: from, to: to); custom = false }.keyboardShortcut(.defaultAction)
                    }
                }
                .padding(16)
                .frame(width: 300)
            }
        }
    }

    private func chip(_ text: String, clear: @escaping () -> Void) -> some View {
        HStack(spacing: 4) {
            Text(text).font(.system(size: 12, weight: .medium))
            Button(action: clear) { LookGlyph(icon: .close, symbol: "xmark", size: 10) }.buttonStyle(.plain)
        }
        .foregroundStyle(Color.signal)
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(Capsule().fill(Color.signal.opacity(0.12)))
    }
}

/// The pictures being paged through, and which one is on screen.
struct RoomPictureSet: Equatable {
    struct Item: Equatable {
        let path: String
        let from: String
        let at: Date
        let seq: Int
    }
    var items: [Item]
    var index: Int
    var current: Item? { items.indices.contains(index) ? items[index] : nil }
}

/// A picture over the room, large, with ‹ › to the one sent before and after it (the arrow keys too), how far along
/// it is, who sent it and when; Esc or a click beside it closes it.
struct RoomPictureViewer: View {
    /// What the user is called on this page's node (audit #1069).
    @Environment(\.youWord) var youWord
    @Bindable var model: RoomsModel
    let set: RoomPictureSet
    @FocusState private var focused: Bool
    @Environment(\.interfaceLook) private var look

    var body: some View {
        ZStack {
            // Round in the classic look, as the cards beside it (user #731: 看图片的这个直角蒙版也改一下).
            RoundedRectangle(cornerRadius: look.isClassic ? Look.panelRadius : 0, style: .continuous).fill(Color.black.opacity(0.82))
                .contentShape(Rectangle()).onTapGesture { model.viewing = nil }
            if let item = set.current {
                VStack(spacing: 12) {
                    picture(item.path)
                        .padding(.horizontal, 72)
                    HStack(spacing: 10) {
                        if item.seq > 0 {
                            Text(item.from == Room.you ? youWord : "@\(item.from)").font(.system(size: 12.5, weight: .semibold))
                            Text(TimeText.at(item.at)).font(.system(size: 12))
                            Button { model.viewing = nil; model.go(to: item.seq) } label: { Text(verbatim: "#\(item.seq)") }.buttonStyle(.plain).font(.system(size: 12)).help("跳到这条消息")
                        }
                        Text(verbatim: "\(set.index + 1) / \(set.items.count)").font(.system(size: 12).monospacedDigit())
                    }
                    .foregroundStyle(.white.opacity(0.85))
                }
                .padding(.vertical, 40)
            }
            HStack {
                arrow("chevron.left", enabled: set.index > 0) { step(-1) }
                Spacer()
                arrow("chevron.right", enabled: set.index < set.items.count - 1) { step(1) }
            }
            .padding(.horizontal, 16)
            VStack {
                HStack {
                    Spacer()
                    Button { model.viewing = nil } label: {
                        Image(systemName: "xmark").font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
                            .frame(width: 32, height: 32).background(Circle().fill(.white.opacity(0.15)))
                    }
                    .buttonStyle(.plain).help("Close (esc)")
                }
                Spacer()
            }
            .padding(16)
        }
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
        .onKeyPress(.leftArrow) { step(-1); return .handled }
        .onKeyPress(.rightArrow) { step(1); return .handled }
        .onKeyPress(.escape) { model.viewing = nil; return .handled }
    }

    private func step(_ by: Int) {
        guard var now = model.viewing else { return }
        let next = now.index + by
        guard now.items.indices.contains(next) else { return }
        now.index = next
        model.viewing = now
    }

    @ViewBuilder
    private func picture(_ path: String) -> some View {
        if let image = model.onThisMac ? NSImage(contentsOfFile: path) : model.largePicture(path) {
            Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: Look.controlRadius, style: .continuous))
                .shadow(color: .black.opacity(0.4), radius: 18, y: 6)
                .onTapGesture {}   // a click on the picture keeps it open
                .contextMenu {
                    Group {
                        Button { model.copyImage(at: path, fallback: image) } label: { Label("Copy Image", systemImage: "photo.on.rectangle") }
                        Button { model.saveAs(file: path) } label: { Label("Save As…", systemImage: "square.and.arrow.down") }
                        Divider()
                        if model.onThisMac {
                            Button { model.openWorkspaceFile(URL(fileURLWithPath: path)) } label: { Label("Open in Default App", systemImage: "arrow.up.forward.app") }
                            Button { model.reveal(path) } label: { Label("Show in Finder", systemImage: "folder") }
                        } else {
                            Button { model.fetch(file: path, as: .download) } label: { Label("Download", systemImage: "arrow.down.circle") }
                            Button { model.fetch(file: path, as: .open) } label: { Label("Download and Open", systemImage: "arrow.down.doc") }
                        }
                        Divider()
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(path, forType: .string)
                        } label: { Label("Copy Path", systemImage: "doc.on.doc") }
                    }
                    .labelStyle(.titleAndIcon)
                }
                .onDrag { model.dragProvider(for: path, fallbackImage: image) ?? NSItemProvider() }
        } else {
            Text(!model.onThisMac || FileManager.default.fileExists(atPath: path) ? "正在取这张图…" : "图片不在了：\((path as NSString).lastPathComponent)")
                .font(.system(size: 13)).foregroundStyle(.white.opacity(0.8))
        }
    }

    private func arrow(_ symbol: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 18, weight: .semibold)).foregroundStyle(.white)
                .frame(width: 44, height: 44).background(Circle().fill(.white.opacity(enabled ? 0.18 : 0.06)))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
        .help(symbol == "chevron.left" ? "上一张 (←)" : "下一张 (→)")
    }
}
