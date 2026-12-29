import AgentSwitchMacCore
import SwiftUI

// Topics found again (user #817–#833: 话题完全没用 · 有什么快速找到话题的方法 · 2和4…同时开放到设置里): the page of
// the topics the user follows, from every channel, each answered where it is listed (as Slack's Threads); and a
// channel's own topics at its side, from the 话题 button on its bar. Settings › Channels says which of them show.

/// Where the topics are found (user #833): the list's Topics entry, the channel bar's 话题 button, or both.
enum RoomTopicEntry: String, CaseIterable {
    case both
    case sidebar
    case header

    static let key = "rooms.topicEntry"

    var title: String {
        switch self {
        case .both: "Sidebar and Channel Bar"
        case .sidebar: "Sidebar Only"
        case .header: "Channel Bar Only"
        }
    }

    var sidebar: Bool { self != .header }
    var header: Bool { self != .sidebar }

    static func load(_ word: String) -> RoomTopicEntry { RoomTopicEntry(rawValue: word) ?? .both }
}

/// The list's Topics entry: one row, how many followed topics have news.
struct RoomTopicsEntryRow: View {
    let count: Int
    let current: Bool
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.interfaceLook) private var look

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                LookGlyph(glyph: "≡", symbol: "bubble.left.and.text.bubble.right", size: 12).foregroundStyle(current ? Color.signal : Look.ink2).frame(width: 14)
                Text("Topics").mono(13, weight: look.isClassic ? .semibold : .regular).foregroundStyle(Look.ink)
                Spacer(minLength: 4)
                if count > 0 {
                    if look.isClassic {
                        Text(verbatim: "\(count)").font(.system(size: 10.5, weight: .bold)).foregroundStyle(.white)
                            .padding(.horizontal, 5).frame(minWidth: 17, minHeight: 17).background(Capsule().fill(Color.signal))
                    } else {
                        Text("[\(count)]").code(11.5).foregroundStyle(Color.signal)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, look.isClassic ? 10 : 12)
            .padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: look.isClassic ? Look.controlRadius : 0).fill(current ? (look.isClassic ? Color.signal.opacity(0.2) : Look.raised) : hovering ? Look.hover : Color.clear))
            .padding(.horizontal, look.isClassic ? 8 : 0)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("你关注的话题，所有群的都在这一页")
    }
}

// MARK: - the Topics page

/// The topics the user follows, from every channel (user #833, the second sketch): a card each with its last
/// replies and a box to answer in; 打开 takes it to its channel, open at the side.
struct RoomTopicsPage: View {
    @Bindable var model: RoomsModel
    @State private var filter = Filter.all
    @Environment(\.interfaceLook) private var look

    enum Filter: String, CaseIterable {
        case news, all, closed
        var title: String {
            switch self {
            case .news: "有新回复"
            case .all: "全部关注"
            case .closed: "已结束"
            }
        }
    }

    private var shown: [FollowedTopic] {
        switch filter {
        case .news: model.followed.filter { $0.unseen && !$0.closed }
        case .all: model.followed.filter { !$0.closed }
        case .closed: model.followed.filter(\.closed)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("Topics").font(.system(size: 13.5, weight: .semibold)).foregroundStyle(Look.ink)
                Text("你关注的话题：你发起的、说过话的、点了关注的").font(.system(size: 12.5)).foregroundStyle(Look.ink2).lineLimit(1)
                Spacer(minLength: 8)
                Picker("", selection: $filter) {
                    ForEach(Filter.allCases, id: \.self) { f in Text(label(f)).tag(f) }
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            .padding(.horizontal, 16)
            .frame(height: 44)
            HairRule(color: look.isClassic ? .clear : Look.line)
            if shown.isEmpty {
                VStack(spacing: 8) {
                    Text(filter == .news ? "没有新回复" : filter == .closed ? "没有已结束的话题" : "还没有关注的话题")
                        .font(.system(size: 13, weight: .medium)).foregroundStyle(Look.ink2)
                    Text("你发起或说过话的话题会自动出现在这里；在话题里点「关注」也行。")
                        .font(.system(size: 12)).foregroundStyle(Look.faint)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 12) {
                        ForEach(shown) { topic in RoomTopicCard(model: model, topic: topic) }
                    }
                    .padding(.horizontal, 20).padding(.vertical, 16)
                    .frame(maxWidth: 820)
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .task { await model.loadFollowed() }
    }

    private func label(_ f: Filter) -> String {
        let n: Int
        switch f {
        case .news: n = model.followed.filter { $0.unseen && !$0.closed }.count
        case .all: n = model.followed.filter { !$0.closed }.count
        case .closed: n = model.followed.filter(\.closed).count
        }
        return n > 0 ? "\(f.title) \(n)" : f.title
    }
}

/// One followed topic on the page: its channel, its first message, its last replies, a box to answer in.
private struct RoomTopicCard: View {
    @Bindable var model: RoomsModel
    let topic: FollowedTopic
    @State private var text = ""
    @State private var sending = false
    @Environment(\.interfaceLook) private var look

    private var room: Room? { model.room?.room.id == topic.room ? model.room : nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("# " + topic.roomName).mono(11.5).foregroundStyle(Look.faint).lineLimit(1)
                if let task = topic.task {
                    RoomTaskStateChip(state: task.state)
                    if let owner = task.owner { Text("@" + owner).font(.system(size: 11.5)).foregroundStyle(Look.ink2) }
                }
                if topic.closed {
                    HStack(spacing: 3) {
                        LookGlyph(icon: .check, symbol: "checkmark.circle.fill", size: 11).foregroundStyle(Color.ok)
                        Text("已结").font(.system(size: 11.5)).foregroundStyle(Look.ink2)
                    }
                }
                Spacer(minLength: 4)
                if topic.unseen {
                    Text("新回复").font(.system(size: 10.5, weight: .bold)).foregroundStyle(.white)
                        .padding(.horizontal, 6).padding(.vertical, 1.5).background(Capsule().fill(Color.signal))
                }
                Text(TimeText.at(Date(timeIntervalSince1970: Double(topic.last.at) / 1000))).font(.system(size: 11.5)).foregroundStyle(Look.faint)
            }
            Text(DispatchMarkdown.preview(topic.task?.title ?? topic.title))
                .font(.system(size: 14, weight: .semibold)).foregroundStyle(Look.ink).lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            if !topic.recent.isEmpty {
                VStack(alignment: .leading, spacing: 1) {
                    if topic.replies > topic.recent.count {
                        Text("…前面还有 \(topic.replies - topic.recent.count) 条").font(.system(size: 11.5)).foregroundStyle(Look.faint).padding(.leading, 6)
                    }
                    ForEach(topic.recent, id: \.seq) { reply in RoomTopicReplyLine(reply: reply, room: room) { model.open(followed: topic) } }
                }
            }
            HStack(spacing: 8) {
                RoomField(prompt: "回复这个话题…", text: $text, submit: send)
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: look.isClassic ? 7 : 0, style: .continuous).fill(Look.raised.opacity(look.isClassic ? 0.7 : 1)))
                    .overlay(RoundedRectangle(cornerRadius: look.isClassic ? 7 : 0, style: .continuous).strokeBorder(Look.line, lineWidth: 1))
                    .disabled(sending)
                Button(action: send) { BracketLabel(word: "Send", key: "↩") }
                    .buttonStyle(BracketButtonStyle(role: .primary))
                    .disabled(sending || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button { model.open(followed: topic) } label: { BracketLabel(word: "Open") }
                    .buttonStyle(BracketButtonStyle())
                    .help("到「\(topic.roomName)」里打开这个话题（\(topic.replies) 条回复）")
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .background(RoundedRectangle(cornerRadius: look.isClassic ? 10 : 0, style: .continuous).fill(Look.panel))
        .overlay(RoundedRectangle(cornerRadius: look.isClassic ? 10 : 0, style: .continuous).strokeBorder(topic.unseen ? Color.signal.opacity(0.55) : Look.line, lineWidth: 1))
    }

    private func send() {
        let said = text
        guard !said.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !sending else { return }
        sending = true
        Task {
            if await model.reply(in: topic, said), text == said { text = "" }
            sending = false
        }
    }
}

// MARK: - a channel's topics at its side

/// The channel's topics, at its side (user #833, the fourth sketch): open ones, then the closed; narrowed to those
/// the user follows, the tasks' or the closed. One taken opens over the list; closed, the list is there again.
struct RoomTopicListPanel: View {
    @Bindable var model: RoomsModel
    let room: Room
    @State private var filter = Filter.all
    @Environment(\.interfaceLook) private var look

    enum Filter: String, CaseIterable {
        case all, following, tasks, closed
        var title: String {
            switch self {
            case .all: "全部"
            case .following: "我关注的"
            case .tasks: "有状态"
            case .closed: "已结"
            }
        }
    }

    struct Item: Identifiable {
        let n: Int
        let info: RoomTopicInfo
        let title: String
        let task: RoomTask?
        /// A chain of answers said in the room, no topic hanging from it (user #1508, lead #1514): not followed nor
        /// closed — the user's if they began it or answered in it (`following`), new to them past where they read the room to.
        var thread = false
        var began = false
        var id: Int { n }
        /// A chain's as the service says (lead #1523); one before it: began or answered in it, the first message on the page.
        var following: Bool { thread && !info.saysFollowing ? began || info.people.contains(Room.you) : info.following }
    }

    private var items: [Item] {
        func title(_ n: Int, _ info: RoomTopicInfo, _ task: RoomTask?) -> String {
            let root = room.messages.first { $0.seq == n }
            return task.map(\.title) ?? (root != nil ? RoomTopicPeek.title(root, n: n, room: room) : (info.title ?? "#\(n)"))
        }
        let topics = room.topics.map { n, info in
            let task = room.tasks.first { $0.topic == n }
            return Item(n: n, info: info, title: title(n, info, task), task: task)
        }
        // `people` are those who answered (as a topic's): the one who began it is the first message's.
        let threads = room.threads.map { n, info in
            Item(n: n, info: info, title: title(n, info, nil), task: nil, thread: true, began: room.messages.first { $0.seq == n }?.from == Room.you)
        }
        return (topics + threads).sorted { ($0.info.last?.at ?? 0) > ($1.info.last?.at ?? 0) }
    }

    private func passes(_ item: Item) -> Bool {
        switch filter {
        case .all: true
        case .following: item.following
        case .tasks: item.task != nil
        case .closed: item.info.closed != nil
        }
    }

    var body: some View {
        let shown = items.filter(passes)
        let open = shown.filter { $0.info.closed == nil }, closed = shown.filter { $0.info.closed != nil }
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("话题").font(.system(size: 13.5, weight: .semibold)).foregroundStyle(Look.ink)
                Text(verbatim: "\(items.count)").font(.system(size: 12, design: look.isClassic ? .default : .monospaced)).foregroundStyle(Look.faint)
                Spacer(minLength: 4)
                Button { model.topicList = false } label: { LookGlyph(icon: .close, symbol: "xmark", size: 12).foregroundStyle(Look.faint) }
                    .buttonStyle(.plain).keyboardShortcut(.cancelAction).help("收起话题列表")
            }
            .padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 8)
            HStack(spacing: 6) {
                ForEach(Filter.allCases, id: \.self) { f in
                    Button { filter = f } label: {
                        Text(f.title).font(.system(size: 11.5, weight: look.isClassic && filter == f ? .semibold : .regular, design: look.isClassic ? .default : .monospaced))
                            .foregroundStyle(filter == f ? Look.ink : Look.ink2)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(RoundedRectangle(cornerRadius: look.isClassic ? 999 : 0, style: .continuous).fill(filter == f ? Look.raised : Color.clear))
                            .overlay(RoundedRectangle(cornerRadius: look.isClassic ? 999 : 0, style: .continuous).strokeBorder(filter == f ? Look.line : Color.clear, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12).padding(.bottom, 8)
            HairRule(color: Look.line)
            if shown.isEmpty {
                Text(items.isEmpty ? "这个群还没有话题。回复一条消息，或在消息上点「回复到话题」，就有了一个。" : "没有这样的话题")
                    .font(.system(size: 12)).foregroundStyle(Look.faint).multilineTextAlignment(.center)
                    .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if !open.isEmpty {
                            if filter != .closed { section("进行中", open.count) }
                            ForEach(open) { item in row(item) }
                        }
                        if !closed.isEmpty {
                            section("已结", closed.count)
                            ForEach(closed) { item in row(item) }
                        }
                    }
                    .padding(.vertical, 6)
                }
            }
        }
        .background(Look.panel)
    }

    private func section(_ title: String, _ count: Int) -> some View {
        HStack(spacing: 6) {
            PartLabel(title)
            Text(verbatim: "\(count)").font(.system(size: 11, design: look.isClassic ? .default : .monospaced)).foregroundStyle(Look.faint)
        }
        .padding(.horizontal, 14).padding(.top, 8).padding(.bottom, 2)
    }

    private func row(_ item: Item) -> some View {
        RoomTopicListRow(item: item, room: room) { model.openTopic = item.n }
    }
}

private struct RoomTopicListRow: View {
    /// What the user is called on this page's node (audit #1069).
    @Environment(\.youWord) var youWord
    let item: RoomTopicListPanel.Item
    let room: Room
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.interfaceLook) private var look

    /// New to the user: a topic's own mark; a chain's, past where the room is read to.
    private var news: Bool {
        guard item.thread else { return item.info.news }
        guard let last = item.info.last, item.info.replies > 0 else { return false }
        return last.from != Room.you && last.seq > room.room.readSeq
    }

    private var line: String {
        guard let last = item.info.last else { return "还没有回复" }
        let who = last.from == Room.you ? youWord : "@" + last.from
        let when = TimeText.at(Date(timeIntervalSince1970: Double(last.at) / 1000))
        if let closed = item.info.closed {
            let body = DispatchMarkdown.stripFenceLines(closed.text)
                .split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            return "结论：" + body
        }
        return "\(item.info.replies) 条回复 · 最后 \(who) · \(when)"
    }

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 8) {
                if look.isClassic {
                    Circle().fill(news ? Color.signal : Color.clear).frame(width: 7, height: 7).padding(.top, 6)
                } else {
                    Rectangle().fill(news ? Color.signal : Color.clear).frame(width: 5, height: 5).padding(.top, 6)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(DispatchMarkdown.preview(item.title)).font(.system(size: 13, weight: news ? .semibold : .regular)).foregroundStyle(item.info.closed == nil ? Look.ink : Look.ink2)
                        .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 6) {
                        if let task = item.task {
                            RoomTaskStateChip(state: task.state.rawValue)
                            if let owner = task.owner { Text("@" + owner).font(.system(size: 11)).foregroundStyle(Look.ink2).fixedSize() }
                        }
                        if item.thread {
                            // Said in the room, every one of it (the panel's Channel badge on each, #5333).
                            RoomAsideLabel(word: "Channel", help: "一串回复：每条都在群里说的，大家都看得到")
                        } else if item.info.following, item.task == nil {
                            LookGlyph(icon: .bellFilled, symbol: "bell.fill", size: 10).foregroundStyle(Look.faint)
                        }
                        if let closed = item.info.closed {
                            Text(DispatchMarkdown.preview("结论：" + DispatchMarkdown.stripFenceLines(closed.text))).font(.system(size: 11.5)).foregroundStyle(Look.faint).lineLimit(1).truncationMode(.tail)
                        } else {
                            Text(line).font(.system(size: 11.5)).foregroundStyle(Look.faint).lineLimit(1).truncationMode(.tail)
                        }
                    }
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: look.isClassic ? 7 : 0, style: .continuous).fill(hovering ? Look.hover : Color.clear))
            .padding(.horizontal, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}
