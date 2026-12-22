import AgentSwitchKit
import SwiftUI

// A room's second version (design-room-ui-v2): the room's beginning at the top of its messages, the search, and
// 等你处理 — what waits on the user in every room.

/// Where the Rooms tab goes: a room — opened at a message, a topic or a member's card when 等你处理 asks — the list of
/// what waits on the user, or the topics the user follows.
enum RoomRoute: Hashable {
    struct Open: Hashable {
        var seq: Int?
        var card: String?
        /// A topic's page, by the message it hangs from (the list's 「话题」, user #782).
        var topic: Int?
    }

    case room(String, Open? = nil)
    case attention
    /// The topics the user follows in every room (user #833).
    case topics
}

/// How many new: a small count, quiet.
struct RoomCount: View {
    let n: Int
    var tone: Color = Theme.inkDim
    @Environment(\.interfaceLook) private var look

    var body: some View {
        if look.isClassic {
            Text("\(n)").font(.system(size: 10.5, weight: .bold)).foregroundStyle(.white)
                .padding(.horizontal, 5).frame(minWidth: 17, minHeight: 17)
                .background(tone, in: Capsule())
        } else {
            Text("[\(n)]").font(.system(size: 11.5, design: .monospaced)).foregroundStyle(tone == Theme.inkDim ? Theme.secondaryInk : tone)
        }
    }
}

/// The room's beginning, above its first message: its name, its topic, and that this is where it starts.
struct RoomOpening: View {
    let detail: RoomDetail
    @Environment(\.interfaceLook) private var look

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if look.isClassic {
                Image(systemName: "bubble.left.and.bubble.right.fill").font(.system(size: 22)).foregroundStyle(Theme.signal)
                    .frame(width: 48, height: 48).background(Theme.panel, in: Circle())
            } else {
                ShadedSpriteView(sprite: .rooms, cell: 3)
            }
            Text(detail.room.name).font(.system(size: 22, weight: .bold)).foregroundStyle(Theme.ink).padding(.top, 4)
            if !detail.room.topic.isEmpty {
                Text(detail.room.topic).font(.system(size: 14)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Text("这是房间的开始。").font(.system(size: 13)).foregroundStyle(Theme.inkDim)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.top, 18)
        .padding(.bottom, 6)
    }
}

/// The search (⌕): words over the whole room, or over the task the timeline is narrowed to; the newest first, each
/// with its author, its time, its task and the words around what was found, marked. A hit tapped is brought into view
/// in the timeline with what came before and after it.
struct RoomSearchPage: View {
    let model: RoomPageModel
    var initial = ""
    /// A hit picked: brought into view, or its topic opened when it was said there only.
    let pick: (RoomMessage) -> Void
    @Environment(AppModel.self) private var app
    @Environment(\.interfaceLook) private var look
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var results: [RoomMessage]?
    @State private var error: String?
    @State private var working = false
    @FocusState private var typing: Bool

    var body: some View {
        let detail = model.detail
        NavigationStack {
            VStack(spacing: 0) {
                field
                HairRule()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if let error { Text(error).font(.footnote).foregroundStyle(Theme.failed).padding(Theme.Space.l) }
                        // Cleared meanwhile, or before an answer that was on its way: gone from what was found too.
                        if let results = results?.filter({ !RoomClear.gone($0.seq, model.clearedUpTo) }) {
                            if results.isEmpty, !query.trimmingCharacters(in: .whitespaces).isEmpty {
                                Text("没有找到“\(query)”。").font(.subheadline).foregroundStyle(.secondary).padding(Theme.Space.l)
                            }
                            ForEach(results) { m in
                                Button { dismiss(); pick(m) } label: { row(m, detail) }.buttonStyle(.plain)
                            }
                        } else {
                            Text(scope + "。结果从新到旧。").font(.system(size: 13)).foregroundStyle(.secondary).padding(Theme.Space.l)
                        }
                    }
                }
                .scrollDismissesKeyboard(.interactively)
            }
            .background { Theme.base.ignoresSafeArea() }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) { Text("搜索").font(.headline) }
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { if look.isClassic { Text("Done") } else { Text("Done").mono(15) } }
                        .tint(look.isClassic ? Theme.signal : Theme.ink)
                }
            }
        }
        .onAppear { query = initial; typing = initial.isEmpty }
        .task(id: query) {
            let q = query
            guard !q.trimmingCharacters(in: .whitespaces).isEmpty else { results = nil; return }
            try? await Task.sleep(for: .milliseconds(280))
            guard !Task.isCancelled else { return }
            working = true
            defer { working = false }
            do {
                let found = try await model.search(q, api: app.api)
                guard q == query else { return }
                results = found
                error = nil
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    /// Where it searches.
    private var scope: String {
        "在整个房间里搜"
    }

    private var field: some View {
        HStack(spacing: 8) {
            if look.isClassic {
                Image(systemName: "magnifyingglass").font(.system(size: 14)).foregroundStyle(Theme.inkDim)
            } else {
                Text("⌕").font(.system(size: 16, weight: .bold, design: .monospaced)).foregroundStyle(Theme.signal)
            }
            TextField(scope, text: $query).autocorrectionDisabled().textInputAutocapitalization(.never).focused($typing).submitLabel(.search)
            if working { BrailleSpinner(color: Theme.secondaryInk) }
            if !query.isEmpty {
                Button { query = "" } label: { LookGlyph(glyph: "×", symbol: "xmark.circle.fill", size: 15) }
                    .buttonStyle(.plain).foregroundStyle(Theme.inkDim).accessibilityLabel("Clear")
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .grounded(look.isClassic ? Theme.panel : Color.clear, radius: 10)
        .framed(Theme.line, radius: look.isClassic ? 10 : 0)
        .padding(.horizontal, Theme.Space.l).padding(.vertical, 10)
    }

    private func row(_ m: RoomMessage, _ detail: RoomDetail?) -> some View {
        let snippet = RoomSnippet.of(m.text, query: query)
        return HStack(alignment: .top, spacing: 10) {
            RoomFaceView(seat: detail?.seat(m.from), handle: m.from, side: 24).padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Text(RoomWords.who(m.from)).font(.system(size: 14, weight: .semibold, design: look.isClassic ? .default : .monospaced)).foregroundStyle(Theme.ink).lineLimit(1)
                    Text(RoomWords.day(m.date) + " " + RoomWords.time(m.date)).mono(11).foregroundStyle(Theme.inkDim)
                }
                (Text(snippet.before) + Text(snippet.hit).bold().foregroundColor(Theme.ink).underline(color: Theme.waiting) + Text(snippet.after))
                    .font(.system(size: 13.5)).foregroundStyle(.secondary).lineLimit(3)
                    .background(alignment: .leading) { EmptyView() }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Theme.Space.l)
        .padding(.vertical, 10)
        .overlay(alignment: .bottom) { HairRule().padding(.leading, look.isClassic ? 50 : 0) }
        .contentShape(Rectangle())
    }
}

/// 等你处理 (user #191: 顶部单独一个入口): what waits on the user's hand in every room, one to a line, the newest first —
/// a member's screen asking, a permission, a stuck task, a question to the user, sessions talking long alone. A tap
/// goes to the room, at the task, the message or the member's card.
struct RoomAttentionPage: View {
    let open: (RoomRoute) -> Void
    @Environment(AppModel.self) private var app
    @Environment(\.interfaceLook) private var look

    var body: some View {
        let items = app.rooms.attention
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if items.isEmpty {
                    Text("没有等你处理的事。会话要你确认权限、信任文件夹，话题卡住，或有人问你问题时，会列在这里。")
                        .font(.subheadline).foregroundStyle(.secondary).padding(Theme.Space.l)
                }
                ForEach(items) { item in
                    Button { open(.room(item.room, Self.where(item))) } label: { row(item) }.buttonStyle(.plain)
                }
            }
            .padding(.vertical, Theme.Space.s)
        }
        .background { ZStack { Theme.base; if !look.isClassic { Scanlines() } }.ignoresSafeArea() }
        .safeAreaInset(edge: .top, spacing: 0) { HairRule() }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .principal) { Text("等你处理").font(.headline) } }
        .refreshable { await app.rooms.refreshAttention(app.api, always: true) }
        .task(id: app.connection.endpoint) {
            while !Task.isCancelled {
                await app.rooms.refreshAttention(app.api, always: true)
                try? await Task.sleep(for: .seconds(4))
            }
        }
    }

    /// Where in the room an item is: the topic that is stuck (user #837), the question, or the member whose screen asks.
    static func `where`(_ item: RoomAttentionItem) -> RoomRoute.Open {
        switch item.kind {
        case .trust, .asks, .permission: return .init(card: item.handle)
        case .blocked: return .init(topic: item.topic)
        case .question: return .init(seq: item.seq)
        case .rounds, .other: return .init()
        }
    }

    private func row(_ item: RoomAttentionItem) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(item.line).font(.system(size: 15)).foregroundStyle(item.urgent ? Theme.waiting : Theme.ink).lineLimit(2)
                Text(item.roomName + " · " + item.date.relative).mono(11.5).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 6)
            LookGlyph.onward().foregroundStyle(Theme.inkDim)
        }
        .padding(.horizontal, Theme.Space.l)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .bottom) { HairRule().padding(.leading, look.isClassic ? Theme.Space.l : 0) }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}
